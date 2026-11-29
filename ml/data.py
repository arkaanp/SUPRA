"""Public hourly model history. Forecast hours after the issue time are never features."""
import concurrent.futures
import datetime as dt
import http.client
import json
import math
from pathlib import Path
import time
from urllib.error import HTTPError
from urllib.parse import urlencode
from urllib.request import HTTPRedirectHandler, Request, build_opener

UTC = dt.timezone.utc
ROOT = Path(__file__).resolve().parent
SITES = [(-6.23,106.83),(-6.37,106.83),(-6.60,106.80),(-6.24,107.00),(-6.18,106.63)]
FIELDS = ['temperature_c','precipitation_mm','pm25_ug_m3','aqi']
SOURCES = {'weather':'Open-Meteo weather models', 'air':'CAMS global via Open-Meteo',
           'attribution':'Open-Meteo.com / Copernicus CAMS, CC BY 4.0',
           'weather_url':'https://open-meteo.com/en/docs',
           'air_url':'https://open-meteo.com/en/docs/air-quality-api'}


class _NoRedirect(HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        raise HTTPError(req.full_url, code, f'Redirect blocked ({msg})', headers, fp)


_OPENER = build_opener(_NoRedirect)


def is_finite_number(value):
    return isinstance(value, (float, int)) and not isinstance(value, bool) and math.isfinite(value)


def utcnow():
    return dt.datetime.now(UTC)


def parse_time(value):
    value = dt.datetime.fromisoformat(value.replace('Z','+00:00'))
    if value.tzinfo is None:
        value = value.replace(tzinfo=UTC)
    return value.astimezone(UTC)


def fetch(url, limit=4_000_000, timeout=15, attempts=2):
    attempts = max(1, int(attempts))
    request = Request(url, headers={'User-Agent':'SUPRA-Commute/1.0', 'Accept':'application/json, application/rss+xml, text/xml'})
    for attempt in range(attempts):
        try:
            with _OPENER.open(request, timeout=timeout) as response:
                body = response.read(limit + 1)
                if len(body) > limit:
                    raise OSError('Provider response too large')
                return body
        except HTTPError as error:
            # Never retry permanent 4xx errors (except 408/429).
            if 400 <= error.code < 500 and error.code not in (408, 429):
                raise
            if attempt + 1 == attempts:
                raise
            time.sleep(0.5)
        except (OSError, http.client.HTTPException):
            if attempt + 1 == attempts:
                raise
            time.sleep(0.5)


def _fetch_provider_series(latitude, longitude, days, kind, base, variables, cache_dir):
    params = dict(latitude=latitude, longitude=longitude, hourly=variables, past_days=days, forecast_days=1, timezone='UTC')
    raw = fetch(base + '?' + urlencode(params), timeout=5 if days <= 3 else 15, attempts=1 if days <= 3 else 2)
    if cache_dir:
        cache_path = Path(cache_dir)
        cache_path.mkdir(parents=True, exist_ok=True)
        (cache_path / f'{latitude}_{longitude}_{kind}.json').write_bytes(raw)
    try:
        value = json.loads(raw)
        hourly = value['hourly']
        times = hourly['time']
        keys = variables.split(',')
        series = [hourly[k] for k in keys]
        if any(len(col) != len(times) for col in series):
            raise OSError('Mismatched provider series lengths')
        return {parse_time(t): [col[i] for col in series] for i, t in enumerate(times)}
    except (KeyError, IndexError, TypeError, ValueError) as error:
        raise OSError(f'Malformed provider payload: {type(error).__name__}') from error


def history(latitude, longitude, days=3, now=None, cache_dir=None):
    now = now or utcnow()
    if now.tzinfo is None:
        now = now.replace(tzinfo=UTC)
    specs = [
        ('weather', 'https://api.open-meteo.com/v1/forecast', 'temperature_2m,precipitation'),
        ('air', 'https://air-quality-api.open-meteo.com/v1/air-quality', 'pm2_5,us_aqi'),
    ]
    if days <= 3:
        with concurrent.futures.ThreadPoolExecutor(max_workers=2) as pool:
            futs = [pool.submit(_fetch_provider_series, latitude, longitude, days, *spec, cache_dir) for spec in specs]
            payloads = [f.result() for f in futs]
    else:
        payloads = [_fetch_provider_series(latitude, longitude, days, *spec, cache_dir) for spec in specs]
    return merge_history(payloads[0], payloads[1], now)


def merge_history(weather, air, now):
    if now.tzinfo is None:
        now = now.replace(tzinfo=UTC)
    rows = []
    for at in sorted(weather.keys() & air.keys()):
        w_vals, a_vals = weather[at], air[at]
        if len(w_vals) != 2 or len(a_vals) != 2:
            continue
        values = list(w_vals) + list(a_vals)
        if at > now or not all(is_finite_number(v) for v in values):
            continue
        if not (-50 <= values[0] <= 60 and 0 <= values[1] <= 500 and 0 <= values[2] <= 2000 and 0 <= values[3] <= 1000):
            continue
        rows.append({'time': at.isoformat(), 'values': [float(v) for v in values]})
    return rows
