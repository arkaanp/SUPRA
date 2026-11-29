import 'package:flutter/material.dart';

import '../models/transit_journey.dart';

class TransitJourneyDetails extends StatelessWidget {
  const TransitJourneyDetails({super.key, required this.journey});
  final TransitJourney journey;
  @override
  Widget build(BuildContext context) {
    final hasSchematicWalk = journey.legs.any(
      (leg) => leg.mode == 'WALK' && leg.geometryKind.startsWith('schematic'),
    );
    final hasSchematicTrack = journey.legs.any(
      (leg) => leg.mode != 'WALK' && leg.geometryKind.startsWith('schematic'),
    );

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Divider(),
        Row(
          children: [
            Icon(
              journey.fareIdr == null
                  ? Icons.payments_outlined
                  : Icons.confirmation_number_outlined,
              size: 14,
              color: journey.fareIdr == null ? Colors.blueGrey : Colors.teal,
            ),
            const SizedBox(width: 6),
            Expanded(
              child: Text(
                journey.fareIdr == null
                    ? 'Fare not reported by transit feed'
                    : 'Estimated fare · Rp ${journey.fareIdr!.toStringAsFixed(0)}',
                style: TextStyle(
                  fontWeight: FontWeight.w700,
                  fontSize: 12,
                  color: journey.fareIdr == null
                      ? Colors.blueGrey
                      : const Color(0xFF0F172A),
                ),
              ),
            ),
          ],
        ),
        const SizedBox(height: 6),
        for (final leg in journey.legs)
          if (leg.mode != 'WALK' || leg.distanceKm > 0.02)
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Icon(
                    leg.mode == 'WALK'
                        ? Icons.directions_walk
                        : leg.mode == 'BUS' || leg.mode == 'TJ'
                        ? Icons.directions_bus
                        : Icons.train,
                    size: 18,
                    color: Colors.teal,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          leg.mode == 'WALK'
                              ? 'Walk approximately ${(leg.distanceKm * 1000).round()} m'
                              : leg.line,
                          style: const TextStyle(
                            fontWeight: FontWeight.w700,
                            fontSize: 12,
                          ),
                        ),
                        Text(
                          '${leg.from} → ${leg.to}',
                          style: const TextStyle(fontSize: 11),
                        ),
                        Text(
                          '${TransitLeg.wib(leg.departure)} → ${TransitLeg.wib(leg.arrival)} · ${leg.estimated ? 'Estimate' : 'Timetable'}',
                          style: const TextStyle(
                            fontSize: 10,
                            color: Colors.blueGrey,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
        if (hasSchematicWalk)
          const Text(
            'Walking connection; not street navigation',
            style: TextStyle(fontSize: 10, color: Colors.blueGrey),
          ),
        if (hasSchematicTrack)
          const Text(
            'Station sequence; not track geometry',
            style: TextStyle(fontSize: 10, color: Colors.blueGrey),
          ),
        Text(
          journey.attribution,
          style: const TextStyle(fontSize: 10, color: Colors.blueGrey),
        ),
      ],
    );
  }
}
