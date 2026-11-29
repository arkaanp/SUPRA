//! Deterministic, idempotent inbox alerts. No LLM events or stale hazard evidence.
use crate::{
    auth::AuthUser,
    conditions::{ConditionsQuery, ConditionsResponse, ConditionsService, Signal},
    db::AppState,
    error::AppResult,
};
use axum::{
    Json,
    extract::{Extension, State},
};
use chrono::{DateTime, Datelike, Utc};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use sqlx::FromRow;
use std::{sync::Arc, time::Duration};
use uuid::Uuid;

pub fn distance_km(a: [f64; 2], b: [f64; 2]) -> f64 {
    let lat = (b[0] - a[0]).to_radians();
    let lon = (b[1] - a[1]).to_radians();
    let h = (lat / 2.0).sin().powi(2)
        + a[0].to_radians().cos() * b[0].to_radians().cos() * (lon / 2.0).sin().powi(2);
    6371.0 * 2.0 * h.sqrt().min(1.0).asin()
}
pub fn due_departure(
    now: DateTime<Utc>,
    days: &[i16],
    minute: i32,
    lead: i32,
) -> Option<DateTime<Utc>> {
    let local = now + chrono::Duration::hours(7);
    for delta in 0..=1 {
        let date = local.date_naive() + chrono::Duration::days(delta);
        if !days.contains(&(date.weekday().num_days_from_monday() as i16)) {
            continue;
        }
        let departure = date
            .and_hms_opt((minute / 60) as u32, (minute % 60) as u32, 0)?
            .and_utc()
            - chrono::Duration::hours(7);
        if departure >= now && departure <= now + chrono::Duration::minutes(lead as i64) {
            return Some(departure);
        }
    }
    None
}
#[derive(FromRow)]
struct Target {
    id: Uuid,
    user_id: Uuid,
    label: String,
    mode: String,
    latitude: f64,
    longitude: f64,
    dest_latitude: f64,
    dest_longitude: f64,
    weekdays: Vec<i16>,
    departure_minute: i32,
    lead_minutes: i32,
    news_enabled: bool,
    news_min_severity: String,
    air: bool,
    rain: bool,
    traffic: bool,
    news: bool,
    route_waypoints: Value,
    planned_departure: DateTime<Utc>,
    is_routine: bool,
}
struct Hazard {
    key: &'static str,
    title: &'static str,
    message: String,
    source: &'static str,
    valid_at: Option<DateTime<Utc>>,
    kind: Option<&'static str>,
    severity: &'static str,
    score: f64,
    location_role: &'static str,
}

fn wib_time(dt: DateTime<Utc>) -> String {
    (dt + chrono::Duration::hours(7))
        .format("%d %b, %H:%M WIB")
        .to_string()
}

fn human_mode(mode: &str) -> &'static str {
    match mode {
        "car" => "Car",
        "motorcycle" => "Motorcycle",
        "walk" => "Walking",
        "public_transit" => "Public Transit",
        _ => "Commute",
    }
}

fn human_source(source: &str, kind: Option<&str>) -> String {
    match source {
        "openaq" => "OpenAQ station".into(),
        "open_meteo_cams" => "CAMS air model".into(),
        "open_meteo" => "Open-Meteo weather".into(),
        "tomtom" => "TomTom live traffic".into(),
        _ => {
            let label = source.replace('_', " ");
            match kind {
                Some(k) if !k.is_empty() => format!("{label} ({})", k.replace('_', " ")),
                _ => label,
            }
        }
    }
}

fn format_news_body(corridor_label: &str, incident: &Incident) -> String {
    let source = if incident.source_name.trim().is_empty() {
        "Publisher"
    } else {
        incident.source_name.trim()
    };
    let location = incident.location_label.trim();
    let header = if location.is_empty() {
        corridor_label.to_string()
    } else {
        format!("{corridor_label} · Near {location}")
    };
    format!(
        "{header}\n{source} report · Published {} · Valid until {}",
        wib_time(incident.published_at),
        wib_time(incident.expires_at)
    )
}

fn news_context(incident: &Incident, target: Option<(Uuid, &'static str)>) -> Value {
    let mut ctx = json!({
        "rule": "verified_news",
        "verified": incident.verified,
        "source_name": incident.source_name,
        "severity_basis": incident.severity_basis,
        "location_label": incident.location_label,
        "location_radius_km": incident.location_radius_km,
        "published_at": incident.published_at,
        "expires_at": incident.expires_at,
        "latitude": incident.latitude,
        "longitude": incident.longitude,
        "source_url": incident.source_url,
    });
    if let (Some((target_id, coverage)), Some(obj)) = (target, ctx.as_object_mut()) {
        obj.insert("target".into(), json!(target_id));
        obj.insert("coverage".into(), json!(coverage));
    }
    ctx
}

fn fresh(s: &Signal, now: DateTime<Utc>) -> bool {
    s.status == "available"
        && s.kind != Some("provider_forecast")
        && s.data.is_some()
        && match s.valid_at {
            Some(at) => {
                at <= now + chrono::Duration::minutes(10) && at >= now - chrono::Duration::hours(3)
            }
            None => s.kind == Some("provider_live_estimate"),
        }
}
fn number(s: &Signal, key: &str) -> Option<f64> {
    s.data.as_ref()?[key]
        .as_f64()
        .filter(|v| v.is_finite() && *v >= 0.0)
}
fn hazards(
    c: &ConditionsResponse,
    now: DateTime<Utc>,
    mode: &str,
    location_role: &'static str,
    air: bool,
    rain: bool,
    traffic: bool,
) -> Vec<Hazard> {
    let mut out = Vec::new();
    if air
        && fresh(&c.air_quality, now)
        && let Some(pm25) = number(&c.air_quality, "pm25_ug_m3").filter(|n| *n >= 35.5)
    {
        let (severity, title) = if pm25 >= 150.5 {
            ("critical", "Very unhealthy PM2.5 near your trip")
        } else if pm25 >= 55.5 {
            ("high", "Unhealthy PM2.5 near your trip")
        } else {
            ("medium", "Elevated PM2.5 near your trip")
        };
        let reading = if c.air_quality.kind == Some("model_estimate") {
            format!(
                "CAMS model PM2.5: {pm25:.1} µg/m³ (model estimate, not a station AQI). Consider wearing a KN95/N95 mask outdoors."
            )
        } else {
            format!(
                "Nearby station PM2.5: {pm25:.1} µg/m³ (point sample, not route-wide AQI). Consider wearing a KN95/N95 mask outdoors."
            )
        };
        out.push(Hazard {
            key: "air",
            title,
            message: reading,
            source: c.air_quality.source,
            valid_at: c.air_quality.valid_at,
            kind: c.air_quality.kind,
            severity,
            score: pm25,
            location_role,
        });
    }
    if rain
        && fresh(&c.weather, now)
        && let Some(precip) = number(&c.weather, "precipitation_mm").filter(|n| *n >= 1.0)
    {
        let (severity, title) = if precip >= 15.0 {
            ("critical", "Heavy rain near your trip")
        } else if precip >= 5.0 {
            ("high", "Moderate rain near your trip")
        } else {
            ("medium", "Rain near your trip")
        };
        out.push(Hazard {
            key: "rain",
            title,
            message: format!(
                "Estimated rain: {precip:.1} mm/h. Carry rain gear and expect wet roads or delays."
            ),
            source: c.weather.source,
            valid_at: c.weather.valid_at,
            kind: c.weather.kind,
            severity,
            score: precip,
            location_role,
        });
    }
    let closed = c
        .traffic
        .data
        .as_ref()
        .is_some_and(|d| d["road_closed"] == true);
    if traffic
        && mode != "walk"
        && fresh(&c.traffic, now)
        && number(&c.traffic, "confidence").is_some_and(|v| v >= 0.5)
    {
        if closed {
            out.push(Hazard {
                key: "traffic",
                title: "Road closure near your trip",
                message: "A nearby road segment is reported closed. Expect detours or delays."
                    .into(),
                source: c.traffic.source,
                valid_at: c.traffic.valid_at,
                kind: c.traffic.kind,
                severity: "critical",
                score: 1000.0,
                location_role,
            });
        } else if let (Some(speed), Some(free)) = (
            number(&c.traffic, "speed_kmh"),
            number(&c.traffic, "free_flow_speed_kmh"),
        ) && free >= 10.0
            && speed < free * 0.5
        {
            let ratio = speed / free;
            let severity = if ratio < 0.25 { "high" } else { "medium" };
            out.push(Hazard {
                key: "traffic",
                title: "Slow traffic near your trip",
                message: format!(
                    "Nearby road speed is {speed:.0} km/h vs {free:.0} km/h free-flow (nearest-road sample)."
                ),
                source: c.traffic.source,
                valid_at: c.traffic.valid_at,
                kind: c.traffic.kind,
                severity,
                score: 1.0 - ratio,
                location_role,
            });
        }
    }
    out
}

fn deduplicate_hazards(hazards: Vec<Hazard>) -> Vec<Hazard> {
    let mut best: Vec<Hazard> = Vec::new();
    for h in hazards {
        if let Some(existing) = best.iter_mut().find(|e| e.key == h.key) {
            let new_rank = severity_rank(h.severity).unwrap_or(0);
            let old_rank = severity_rank(existing.severity).unwrap_or(0);
            if new_rank > old_rank || (new_rank == old_rank && h.score > existing.score) {
                *existing = h;
            }
        } else {
            best.push(h);
        }
    }
    best
}

#[derive(Deserialize, Clone)]
pub(crate) struct Incident {
    id: String,
    title: String,
    source_url: String,
    latitude: f64,
    longitude: f64,
    published_at: DateTime<Utc>,
    starts_at: DateTime<Utc>,
    expires_at: DateTime<Utc>,
    #[serde(default)]
    verified: bool,
    #[serde(default)]
    source_name: String,
    #[serde(default)]
    location_label: String,
    #[serde(default)]
    location_radius_km: f64,
    #[serde(default = "default_severity")]
    severity: String,
    #[serde(default)]
    severity_basis: String,
}
fn default_severity() -> String {
    "low".into()
}
pub fn severity_rank(s: &str) -> Option<u8> {
    match s {
        "low" => Some(0),
        "medium" => Some(1),
        "high" => Some(2),
        "critical" => Some(3),
        _ => None,
    }
}
fn meets_severity(value: &str, minimum: &str) -> bool {
    match (severity_rank(value), severity_rank(minimum)) {
        (Some(a), Some(b)) => a >= b,
        _ => false,
    }
}
fn valid_incident(i: &Incident, now: DateTime<Utc>) -> bool {
    (i.verified
        || (i.source_name == "ANTARA"
            && reqwest::Url::parse(&i.source_url).is_ok_and(|u| {
                u.host_str()
                    .is_some_and(|h| h == "antaranews.com" || h.ends_with(".antaranews.com"))
            })))
        && severity_rank(&i.severity).is_some()
        && i.location_radius_km.is_finite()
        && (0.0..=45.0).contains(&i.location_radius_km)
        && !i.id.is_empty()
        && i.id.len() <= 200
        && !i.title.trim().is_empty()
        && i.title.len() <= 240
        && crate::commutes::coordinate(i.latitude, i.longitude)
        && i.source_url.len() <= 2000
        && reqwest::Url::parse(&i.source_url).is_ok_and(|u| {
            u.scheme() == "https"
                && u.host_str().is_some()
                && u.username().is_empty()
                && u.password().is_none()
        })
        && i.published_at <= now + chrono::Duration::minutes(5)
        && i.published_at >= now - chrono::Duration::hours(48)
        && i.expires_at > now
        && i.starts_at < i.expires_at
        && i.expires_at <= now + chrono::Duration::days(7)
}
async fn incidents() -> Vec<Incident> {
    let url = std::env::var("NEWS_INCIDENTS_URL")
        .ok()
        .filter(|s| !s.trim().is_empty())
        .unwrap_or_else(|| format!("{}/v1/news", crate::intelligence::base_url()));
    let fetch = async {
        let client = reqwest::Client::builder()
            .timeout(Duration::from_secs(8))
            .redirect(reqwest::redirect::Policy::none())
            .build()
            .ok()?;
        let mut response = client.get(url).send().await.ok()?;
        if !response.status().is_success() {
            return None;
        }
        let mut bytes = Vec::new();
        while let Some(chunk) = response.chunk().await.ok()? {
            if bytes.len() + chunk.len() > 1_000_000 {
                return None;
            }
            bytes.extend_from_slice(&chunk);
        }
        let now = Utc::now();
        Some(
            serde_json::from_slice::<Vec<Incident>>(&bytes)
                .ok()?
                .into_iter()
                .filter(|i| valid_incident(i, now))
                .take(100)
                .collect(),
        )
    };
    fetch.await.unwrap_or_default()
}
fn relevant(i: &Incident, t: &Target) -> bool {
    let point = [i.latitude, i.longitude];
    let path: Vec<[f64; 2]> = t
        .route_waypoints
        .as_array()
        .into_iter()
        .flatten()
        .filter_map(|p| Some([p["lat"].as_f64()?, p["lng"].as_f64()?]))
        .collect();
    if path.len() < 2 {
        return distance_km(point, [t.latitude, t.longitude])
            .min(distance_km(point, [t.dest_latitude, t.dest_longitude]))
            <= 3.0 + i.location_radius_km;
    }
    // Local equirectangular segment distance, only on actual saved geometry.
    let scale = 111.32 * point[0].to_radians().cos();
    let xy = |p: [f64; 2]| [p[1] * scale, p[0] * 110.574];
    let p = xy(point);
    path.windows(2).any(|s| {
        let a = xy(s[0]);
        let b = xy(s[1]);
        let dx = b[0] - a[0];
        let dy = b[1] - a[1];
        let len = dx * dx + dy * dy;
        let f = if len == 0.0 {
            0.0
        } else {
            ((p[0] - a[0]) * dx + (p[1] - a[1]) * dy) / len
        }
        .clamp(0.0, 1.0);
        ((p[0] - a[0] - f * dx).powi(2) + (p[1] - a[1] - f * dy).powi(2)).sqrt()
            <= 1.5 + i.location_radius_km
    })
}
#[derive(Default, Serialize)]
pub struct Evaluation {
    pub evaluated: usize,
    pub created: u64,
    pub news_configured: bool,
    pub scheduler_enabled: bool,
}
pub async fn evaluate(
    s: &AppState,
    conditions: &ConditionsService,
    user: Option<Uuid>,
) -> AppResult<Evaluation> {
    let now = Utc::now();
    let mut targets:Vec<Target>=sqlx::query_as("SELECT r.id,r.user_id,r.label,r.mode,o.latitude,o.longitude,d.latitude AS dest_latitude,d.longitude AS dest_longitude,r.weekdays,r.departure_minute,r.lead_minutes,r.news_enabled,COALESCE(p.alert_unhealthy_aqi,true) AS air,COALESCE(p.alert_heavy_rain,true) AS rain,COALESCE(p.alert_severe_traffic,true) AS traffic,COALESCE(p.alert_relevant_news,true) AS news,COALESCE(p.news_min_severity,'low') AS news_min_severity,'[]'::jsonb AS route_waypoints,now() AS planned_departure,true AS is_routine FROM routine_trips r JOIN saved_places o ON o.id=r.origin_id AND o.user_id=r.user_id JOIN saved_places d ON d.id=r.destination_id AND d.user_id=r.user_id LEFT JOIN notification_preferences p ON p.user_id=r.user_id WHERE r.enabled AND r.alerts_enabled AND ($1::uuid IS NULL OR r.user_id=$1) AND (r.last_checked_at IS NULL OR r.last_checked_at<now()-interval '5 minutes') ORDER BY r.last_checked_at NULLS FIRST LIMIT 20")
        .bind(user).fetch_all(&s.pool).await?;
    targets.extend(sqlx::query_as::<_,Target>("SELECT t.id,t.user_id,t.name AS label,t.transport_mode AS mode,t.start_latitude AS latitude,t.start_longitude AS longitude,t.destination_latitude AS dest_latitude,t.destination_longitude AS dest_longitude,ARRAY[]::smallint[] AS weekdays,0 AS departure_minute,30 AS lead_minutes,true AS news_enabled,COALESCE(p.alert_unhealthy_aqi,true) AS air,COALESCE(p.alert_heavy_rain,true) AS rain,COALESCE(p.alert_severe_traffic,true) AS traffic,COALESCE(p.alert_relevant_news,true) AS news,COALESCE(p.news_min_severity,'low') AS news_min_severity,t.route_waypoints,t.planned_departure,false AS is_routine FROM trips t LEFT JOIN notification_preferences p ON p.user_id=t.user_id WHERE t.active_until>now() AND t.confirmed_at IS NOT NULL AND t.start_latitude IS NOT NULL AND t.planned_departure<=now()+interval '30 minutes' AND ($1::uuid IS NULL OR t.user_id=$1) AND (t.last_checked_at IS NULL OR t.last_checked_at<now()-interval '5 minutes') ORDER BY t.last_checked_at NULLS FIRST LIMIT 20")
        .bind(user).fetch_all(&s.pool).await?);
    let news = if targets.iter().any(|t| t.news && t.news_enabled) {
        incidents().await
    } else {
        Vec::new()
    };
    let mut result = Evaluation {
        news_configured: true,
        scheduler_enabled: enabled(),
        ..Default::default()
    };
    for t in targets {
        let departure = if t.is_routine {
            due_departure(now, &t.weekdays, t.departure_minute, t.lead_minutes)
        } else {
            Some(t.planned_departure)
        };
        let Some(departure) = departure else {
            continue;
        };
        let table = if t.is_routine {
            "routine_trips"
        } else {
            "trips"
        };
        let claim=sqlx::query(&format!("UPDATE {table} SET last_checked_at=$1 WHERE id=$2 AND user_id=$3 AND (last_checked_at IS NULL OR last_checked_at<$1-interval '5 minutes')"))
            .bind(now).bind(t.id).bind(t.user_id).execute(&s.pool).await?;
        if claim.rows_affected() == 0 {
            continue;
        }
        let key = format!(
            "{}:{}",
            t.id,
            if t.is_routine {
                departure.to_rfc3339()
            } else {
                "active".into()
            }
        );
        result.evaluated += 1;
        let before_target = result.created;
        let mut candidates = Vec::new();
        if t.air || t.rain || t.traffic {
            let q_origin = ConditionsQuery {
                latitude: t.latitude,
                longitude: t.longitude,
                adm4: None,
            };
            let q_dest = ConditionsQuery {
                latitude: t.dest_latitude,
                longitude: t.dest_longitude,
                adm4: None,
            };
            let (c_origin, c_dest) =
                tokio::join!(conditions.lookup(&q_origin), conditions.lookup(&q_dest),);
            candidates.extend(hazards(
                &c_origin, now, &t.mode, "origin", t.air, t.rain, t.traffic,
            ));
            candidates.extend(hazards(
                &c_dest,
                now,
                &t.mode,
                "destination",
                t.air,
                t.rain,
                t.traffic,
            ));
        }
        for h in deduplicate_hazards(candidates) {
            let event = format!("{key}:{}", h.key);
            let context = json!({
                "rule": h.key,
                "source": h.source,
                "kind": h.kind,
                "valid_at": h.valid_at,
                "mode": t.mode,
                "location_role": h.location_role,
                "target": t.id
            });
            let body = format!(
                "{} ({})\n{}\n{} · {}",
                t.label,
                human_mode(&t.mode),
                h.message,
                human_source(h.source, h.kind),
                wib_time(h.valid_at.unwrap_or(now))
            );
            result.created+=sqlx::query("INSERT INTO notifications(user_id,title,message_body,severity,event_key,context) VALUES($1,$2,$3,$6,$4,$5) ON CONFLICT(user_id,event_key) WHERE event_key IS NOT NULL DO NOTHING")
                .bind(t.user_id).bind(h.title).bind(body).bind(event).bind(context).bind(h.severity).execute(&s.pool).await?.rows_affected();
        }
        if t.news && t.news_enabled {
            let coverage = if t.route_waypoints.as_array().is_some_and(|a| a.len() > 1) {
                "route_corridor"
            } else {
                "endpoints_only"
            };
            let corridor_label = if t.is_routine {
                format!("Near your routine ({})", t.label)
            } else {
                format!("Near your trip ({})", t.label)
            };
            for i in news.iter().filter(|i| {
                i.starts_at <= departure + chrono::Duration::hours(2)
                    && i.expires_at > departure
                    && relevant(i, &t)
                    && meets_severity(&i.severity, &t.news_min_severity)
            }) {
                result.created+=sqlx::query("INSERT INTO notifications(user_id,title,message_body,severity,event_key,source_url,context) VALUES($1,$2,$3,$7,$4,$5,$6) ON CONFLICT(user_id,event_key) WHERE event_key IS NOT NULL DO NOTHING")
                    .bind(t.user_id)
                    .bind(&i.title)
                    .bind(format_news_body(&corridor_label, i))
                    .bind(format!("news:{}", i.id))
                    .bind(&i.source_url)
                    .bind(news_context(i, Some((t.id, coverage))))
                    .bind(&i.severity)
                    .execute(&s.pool).await?.rows_affected();
            }
        }
        sqlx::query("INSERT INTO alert_decisions(user_id,target_key,outcome) VALUES($1,$2,$3)")
            .bind(t.user_id)
            .bind(key)
            .bind(format!(
                "evaluated; {} notifications created for target; fresh signals only",
                result.created - before_target
            ))
            .execute(&s.pool)
            .await?;
    }
    Ok(result)
}
pub fn enabled() -> bool {
    std::env::var("ALERTS_ENABLED").is_ok_and(|s| s == "true")
}
pub async fn evaluate_user(
    State(s): State<AppState>,
    Extension(u): Extension<AuthUser>,
    Extension(c): Extension<Arc<ConditionsService>>,
) -> (axum::http::StatusCode, Json<Value>) {
    tokio::spawn(async move {
        let (hazards, news) = tokio::join!(
            evaluate(&s, &c, Some(u.id)),
            evaluate_verified_news_for_user(&s, &c, u.id)
        );
        if hazards.is_err() {
            tracing::warn!("Manual hazard evaluation failed")
        }
        if news.is_err() {
            tracing::warn!("Manual publisher news evaluation failed")
        }
    });
    let response = json!({
        "queued": true,
        "news_configured": true,
        "news_source": "ANTARA RSS or configured incident feed",
        "scheduler_enabled": enabled()
    });
    (axum::http::StatusCode::ACCEPTED, Json(response))
}

pub(crate) async fn evaluate_verified_news_for_user(
    s: &AppState,
    _conditions: &ConditionsService,
    user_id: Uuid,
) -> AppResult<u64> {
    let allowed:bool=sqlx::query_scalar("SELECT COALESCE((SELECT alert_relevant_news FROM notification_preferences WHERE user_id=$1),true)")
        .bind(user_id).fetch_one(&s.pool).await?;
    if !allowed {
        return Ok(0);
    }
    let verified_news = incidents().await;
    store_news_for_user(s, user_id, &verified_news).await
}
pub(crate) async fn store_news_for_user(
    s: &AppState,
    user_id: Uuid,
    verified_news: &[Incident],
) -> AppResult<u64> {
    let Some((allowed, minimum)): Option<(bool, String)> = sqlx::query_as(
        "SELECT COALESCE(p.alert_relevant_news,true),COALESCE(p.news_min_severity,'low') FROM users u LEFT JOIN notification_preferences p ON p.user_id=u.id WHERE u.id=$1",
    )
    .bind(user_id)
    .fetch_optional(&s.pool)
    .await?
    else {
        return Ok(0);
    };
    if !allowed {
        return Ok(0);
    }
    let mut created = 0_u64;

    // Fetch user's recent trips and enabled routines to match corridor relevance.
    let user_trips: Vec<(String, Option<f64>, Option<f64>, Option<f64>, Option<f64>, Value, bool)> =
        sqlx::query_as(
            "SELECT name, start_latitude, start_longitude, destination_latitude, destination_longitude, COALESCE(route_waypoints, '[]'::jsonb), false AS is_routine \
             FROM trips WHERE user_id = $1 AND start_latitude IS NOT NULL AND destination_latitude IS NOT NULL ORDER BY created_at DESC LIMIT 5",
        )
        .bind(user_id)
        .fetch_all(&s.pool)
        .await?;

    let mut corridors = user_trips;
    let user_routines: Vec<(String, Option<f64>, Option<f64>, Option<f64>, Option<f64>, Value, bool)> =
        sqlx::query_as(
            "SELECT r.label, o.latitude, o.longitude, d.latitude, d.longitude, '[]'::jsonb, true AS is_routine \
             FROM routine_trips r \
             JOIN saved_places o ON o.id = r.origin_id AND o.user_id = r.user_id \
             JOIN saved_places d ON d.id = r.destination_id AND d.user_id = r.user_id \
             WHERE r.user_id = $1 AND r.enabled AND r.news_enabled ORDER BY r.updated_at DESC LIMIT 10",
        )
        .bind(user_id)
        .fetch_all(&s.pool)
        .await?;
    corridors.extend(user_routines);

    let now = Utc::now();
    for incident in verified_news
        .iter()
        .filter(|i| valid_incident(i, now) && meets_severity(&i.severity, &minimum))
    {
        let mut matched_label: Option<String> = None;
        for (name, s_lat, s_lon, d_lat, d_lon, waypoints, is_routine) in &corridors {
            if let (Some(slat), Some(slon), Some(dlat), Some(dlon)) = (s_lat, s_lon, d_lat, d_lon) {
                let target = Target {
                    id: Uuid::nil(),
                    user_id,
                    label: name.clone(),
                    mode: "commute".into(),
                    latitude: *slat,
                    longitude: *slon,
                    dest_latitude: *dlat,
                    dest_longitude: *dlon,
                    weekdays: Vec::new(),
                    departure_minute: 0,
                    lead_minutes: 30,
                    news_enabled: true,
                    news_min_severity: minimum.clone(),
                    air: true,
                    rain: true,
                    traffic: true,
                    news: true,
                    route_waypoints: waypoints.clone(),
                    planned_departure: now,
                    is_routine: *is_routine,
                };
                if relevant(incident, &target) {
                    matched_label = Some(if *is_routine {
                        format!("Near your routine ({name})")
                    } else {
                        format!("Near your trip ({name})")
                    });
                    break;
                }
            }
        }
        if !corridors.is_empty() && matched_label.is_none() {
            continue;
        }
        let corridor_label = matched_label.unwrap_or_else(|| "Jabodetabek commuter news".into());
        let event_key = format!("news:{}", incident.id);
        let body = format_news_body(&corridor_label, incident);
        let ctx = news_context(incident, None);
        created += sqlx::query(
            "INSERT INTO notifications(user_id, title, message_body, severity, event_key, source_url, context) \
             VALUES($1, $2, $3, $7, $4, $5, $6) \
             ON CONFLICT(user_id, event_key) WHERE event_key IS NOT NULL DO UPDATE \
             SET severity=EXCLUDED.severity, context=EXCLUDED.context, message_body=EXCLUDED.message_body \
             WHERE notifications.deleted_at IS NULL \
               AND (notifications.severity IS DISTINCT FROM EXCLUDED.severity OR notifications.context->>'latitude' IS NULL)",
        )
        .bind(user_id)
        .bind(&incident.title)
        .bind(body)
        .bind(event_key)
        .bind(&incident.source_url)
        .bind(ctx)
        .bind(&incident.severity)
        .execute(&s.pool)
        .await?
        .rows_affected();
    }

    Ok(created)
}
pub fn start(s: AppState, c: Arc<ConditionsService>) {
    if !enabled() {
        return;
    }
    tokio::spawn(async move {
        let mut interval = tokio::time::interval(Duration::from_secs(60));
        interval.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
        let mut cursor = Uuid::nil();
        loop {
            interval.tick().await;
            if evaluate(&s, &c, None).await.is_err() {
                tracing::warn!("Alert evaluation failed; no synthetic notifications substituted");
            }
            let users:Vec<Uuid>=sqlx::query_scalar("SELECT u.id FROM users u LEFT JOIN notification_preferences p ON p.user_id=u.id WHERE COALESCE(p.alert_relevant_news,true) AND u.id>$1 ORDER BY u.id LIMIT 20")
                .bind(cursor).fetch_all(&s.pool).await.unwrap_or_default();
            cursor = if users.len() < 20 {
                Uuid::nil()
            } else {
                users.last().copied().unwrap_or(Uuid::nil())
            };
            if !users.is_empty() {
                let shared_news = incidents().await;
                for user_id in users {
                    if store_news_for_user(&s, user_id, &shared_news).await.is_err() {
                        tracing::warn!("Scheduled publisher news check failed")
                    }
                }
            }
            let _ = sqlx::query(
                "DELETE FROM alert_decisions WHERE checked_at<now()-interval '30 days'",
            )
            .execute(&s.pool)
            .await;
        }
    });
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn news_thresholds_are_ordered_and_unknown_values_are_rejected() {
        assert!(meets_severity("critical", "high"));
        assert!(meets_severity("medium", "medium"));
        assert!(!meets_severity("low", "medium"));
        assert!(!meets_severity("medium", "high"));
        assert!(!meets_severity("unknown", "low"));
    }
    #[test]
    fn handles_midnight_and_weekdays() {
        let now = DateTime::parse_from_rfc3339("2026-11-08T16:50:00Z")
            .unwrap()
            .with_timezone(&Utc);
        let due = due_departure(now, &[0], 10, 30).unwrap();
        assert_eq!(due.to_rfc3339(), "2026-11-08T17:10:00+00:00");
        assert!(due_departure(now, &[1], 10, 30).is_none());
    }
    #[tokio::test]
    async fn manual_evaluation_returns_before_database_or_provider_work() {
        let state = AppState::new_lazy("postgres://localhost/unused_test").unwrap();
        let conditions = Arc::new(ConditionsService::from_env());
        let (status, Json(body)) = tokio::time::timeout(
            Duration::from_millis(100),
            evaluate_user(
                State(state),
                Extension(AuthUser {
                    id: Uuid::new_v4(),
                    email: "demo@example.invalid".into(),
                }),
                Extension(conditions),
            ),
        )
        .await
        .expect("queue acknowledgement must not wait for dependencies");
        assert_eq!(status, axum::http::StatusCode::ACCEPTED);
        assert_eq!(body["queued"], true);
        assert!(body.get("created").is_none());
    }

    #[test]
    fn stale_or_forecast_signals_are_not_current_hazards() {
        let s = Signal {
            status: "stale",
            source: "openaq",
            kind: Some("station_observation"),
            valid_at: Some(Utc::now()),
            message: String::new(),
            data: Some(json!({"pm25_ug_m3":100})),
        };
        assert!(!fresh(&s, Utc::now()));
    }

    fn clone_incident(i: &Incident) -> Incident {
        i.clone()
    }

    #[test]
    fn incident_validation_and_relevance_rules() {
        let now = Utc::now();
        let valid = Incident {
            severity: "low".into(),
            severity_basis: String::new(),
            source_name: String::new(),
            location_label: String::new(),
            location_radius_km: 0.0,
            id: "inc-1".into(),
            title: "Road closure on Jl. Sudirman".into(),
            source_url: "https://example.com/incident-1".into(),
            latitude: -6.21,
            longitude: 106.82,
            published_at: now - chrono::Duration::hours(1),
            starts_at: now - chrono::Duration::minutes(30),
            expires_at: now + chrono::Duration::hours(2),
            verified: true,
        };
        assert!(valid_incident(&valid, now));

        let unverified = Incident {
            verified: false,
            ..clone_incident(&valid)
        };
        assert!(!valid_incident(&unverified, now));
        let publisher = Incident {
            source_name: "ANTARA".into(),
            source_url: "https://www.antaranews.com/berita/fixture-only".into(),
            verified: false,
            location_label: "Depok".into(),
            location_radius_km: 10.0,
            ..valid.clone()
        };
        assert!(valid_incident(&publisher, now));
        let spoof = Incident {
            source_url: "https://www.antaranews.com.evil.test/berita".into(),
            ..publisher.clone()
        };
        assert!(!valid_incident(&spoof, now));
        let too_broad = Incident {
            location_radius_km: 100.0,
            ..publisher.clone()
        };
        assert!(!valid_incident(&too_broad, now));

        let http_url = Incident {
            source_url: "http://example.com/inc".into(),
            ..clone_incident(&valid)
        };
        assert!(!valid_incident(&http_url, now));

        let userpass_url = Incident {
            source_url: "https://user:pass@example.com/inc".into(),
            ..clone_incident(&valid)
        };
        assert!(!valid_incident(&userpass_url, now));

        let expired = Incident {
            expires_at: now - chrono::Duration::minutes(10),
            ..clone_incident(&valid)
        };
        assert!(!valid_incident(&expired, now));

        let out_of_bounds = Incident {
            latitude: -7.5,
            ..clone_incident(&valid)
        };
        assert!(!valid_incident(&out_of_bounds, now));

        let target = Target {
            id: Uuid::new_v4(),
            user_id: Uuid::new_v4(),
            label: "Daily Commute".into(),
            mode: "motorcycle".into(),
            latitude: -6.20,
            longitude: 106.81,
            dest_latitude: -6.25,
            dest_longitude: 106.85,
            weekdays: vec![0, 1, 2, 3, 4],
            departure_minute: 420,
            lead_minutes: 30,
            news_enabled: true,
            news_min_severity: "low".into(),
            air: true,
            rain: true,
            traffic: true,
            news: true,
            route_waypoints: json!([]),
            planned_departure: now + chrono::Duration::minutes(15),
            is_routine: true,
        };
        // Incident at -6.21, 106.82 is ~1.5km from origin (-6.20, 106.81) -> relevant
        assert!(relevant(&valid, &target));

        // Incident at -6.35, 106.70 is > 15km away -> not relevant
        let distant = Incident {
            latitude: -6.35,
            longitude: 106.70,
            ..clone_incident(&valid)
        };
        assert!(!relevant(&distant, &target));
    }

    #[test]
    fn hazards_detects_air_rain_traffic_and_ignores_low_confidence() {
        let now = Utc::now();
        let resp = ConditionsResponse {
            latitude: -6.2,
            longitude: 106.8,
            retrieved_at: now,
            air_quality: Signal {
                status: "available",
                source: "openaq",
                kind: Some("station_observation"),
                valid_at: Some(now),
                message: "".into(),
                data: Some(json!({"pm25_ug_m3": 40.0})),
            },
            weather: Signal {
                status: "available",
                source: "open_meteo",
                kind: Some("model_estimate"),
                valid_at: Some(now),
                message: "".into(),
                data: Some(json!({"precipitation_mm": 2.5})),
            },
            traffic: Signal {
                status: "available",
                source: "tomtom",
                kind: Some("provider_live_estimate"),
                valid_at: None,
                message: "".into(),
                data: Some(json!({
                    "speed_kmh": 10.0,
                    "free_flow_speed_kmh": 40.0,
                    "confidence": 0.8,
                    "road_closed": false
                })),
            },
        };
        let detected = hazards(&resp, now, "car", "origin", true, true, true);
        assert_eq!(detected.len(), 3);
        assert_eq!(detected[0].key, "air");
        assert_eq!(detected[0].severity, "medium");
        assert_eq!(detected[1].key, "rain");
        assert_eq!(detected[1].severity, "medium");
        assert_eq!(detected[2].key, "traffic");
        assert_eq!(detected[2].severity, "medium");

        let walk_detected = hazards(&resp, now, "walk", "origin", true, true, true);
        assert_eq!(walk_detected.len(), 2);
        assert!(walk_detected.iter().all(|h| h.key != "traffic"));

        let low_conf = ConditionsResponse {
            latitude: -6.2,
            longitude: 106.8,
            retrieved_at: now,
            air_quality: resp.air_quality.clone(),
            weather: resp.weather.clone(),
            traffic: Signal {
                status: "available",
                source: "tomtom",
                kind: Some("provider_live_estimate"),
                valid_at: None,
                message: "".into(),
                data: Some(json!({
                    "speed_kmh": 5.0,
                    "free_flow_speed_kmh": 40.0,
                    "confidence": 0.3
                })),
            },
        };
        let detected_low = hazards(&low_conf, now, "car", "origin", true, true, true);
        assert_eq!(detected_low.len(), 2);
    }

    #[test]
    fn hazards_tier_severity_deduplicate_and_format_wib_cleanly() {
        let now = DateTime::parse_from_rfc3339("2026-11-23T06:00:00Z")
            .unwrap()
            .with_timezone(&Utc);
        let origin = ConditionsResponse {
            latitude: -6.2,
            longitude: 106.8,
            retrieved_at: now,
            air_quality: Signal {
                status: "available",
                source: "open_meteo_cams",
                kind: Some("model_estimate"),
                valid_at: Some(now),
                message: String::new(),
                data: Some(json!({"pm25_ug_m3": 42.0})),
            },
            weather: Signal {
                status: "available",
                source: "open_meteo",
                kind: Some("model_estimate"),
                valid_at: Some(now),
                message: String::new(),
                data: Some(json!({"precipitation_mm": 18.0})),
            },
            traffic: Signal {
                status: "unavailable",
                source: "tomtom",
                kind: None,
                valid_at: None,
                message: String::new(),
                data: None,
            },
        };
        let dest = ConditionsResponse {
            latitude: -6.3,
            longitude: 106.85,
            retrieved_at: now,
            air_quality: Signal {
                status: "available",
                source: "openaq",
                kind: Some("station_observation"),
                valid_at: Some(now),
                message: String::new(),
                data: Some(json!({"pm25_ug_m3": 160.0})),
            },
            weather: Signal {
                status: "available",
                source: "open_meteo",
                kind: Some("model_estimate"),
                valid_at: Some(now),
                message: String::new(),
                data: Some(json!({"precipitation_mm": 2.0})),
            },
            traffic: Signal {
                status: "available",
                source: "tomtom",
                kind: Some("provider_live_estimate"),
                valid_at: None,
                message: String::new(),
                data: Some(json!({"road_closed": true, "confidence": 0.9})),
            },
        };

        let mut all = hazards(&origin, now, "motorcycle", "origin", true, true, true);
        assert!(all[0].message.contains("CAMS model PM2.5"));
        all.extend(hazards(&dest, now, "motorcycle", "destination", true, true, true));

        let deduped = deduplicate_hazards(all);
        assert_eq!(deduped.len(), 3);
        let air = deduped.iter().find(|h| h.key == "air").unwrap();
        assert_eq!(air.severity, "critical");
        assert_eq!(air.location_role, "destination");
        let rain = deduped.iter().find(|h| h.key == "rain").unwrap();
        assert_eq!(rain.severity, "critical");
        assert_eq!(rain.location_role, "origin");
        let traffic = deduped.iter().find(|h| h.key == "traffic").unwrap();
        assert_eq!(traffic.severity, "critical");

        let news = Incident {
            id: "n-1".into(),
            title: "Flooding on Jl. Kemang".into(),
            source_url: "https://www.antaranews.com/berita/1".into(),
            latitude: -6.26,
            longitude: 106.81,
            published_at: now,
            starts_at: now,
            expires_at: now + chrono::Duration::hours(6),
            verified: true,
            source_name: "ANTARA".into(),
            location_label: String::new(),
            location_radius_km: 5.0,
            severity: "high".into(),
            severity_basis: String::new(),
        };
        let body = format_news_body("Near your routine (Work)", &news);
        assert!(body.contains("23 Nov, 13:00 WIB"));
        assert!(!body.contains("https://"));
        assert!(!body.contains("Near  "));
    }
}
