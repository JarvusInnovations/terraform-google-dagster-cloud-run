---
status: planned
depends: [bucket-sensors]
specs:
  - specs/module-interface.md
awaits:
  - "Maintainer picks how a bucket sensor wakes a deployment behind direct IAP: a relay built into the module (recommended), a custom OAuth client as the OIDC audience, or only a switch that drops the push wake"
issues: []
---

# Plan: Bucket sensor wake behind direct IAP

## Scope

With `iap_allowed_domain` set, a file landing in a watched bucket wakes an
`on-demand` instance with nothing added outside the module. Today the module's
push wake is refused by IAP (Pub/Sub push can attach only an OIDC token), the
refused deliveries retry until the wake subscription's retention drops them, and
a consumer has to add its own relay. See
[bucket-sensors](bucket-sensors.md), Notes, step 7, for the measurements and the
three options.

Recommended, pending the decision: with IAP on, the module replaces the push
wake with a relay of its own, shaped like the wake `wake_schedules` already uses
behind IAP: something Google-native receives the topic's event and makes the
request with an access token of the wake invoker. The consumer-built relay that
is proven today is an Eventarc trigger per sensor starting one Workflows
workflow per deployment. Without IAP nothing changes.

Out of scope: sensors on sources other than a bucket.

## Implements

To be written first: an amendment to "Wakes behind IAP" in
[specs/module-interface.md](../specs/module-interface.md) covering bucket
sensors.

## Approach

1. Spec change, once the option is chosen.
2. Offline: with IAP on, the push wake subscription is not created and the
   relay is; with IAP off, every existing address is unchanged.
3. Real apply on a deployment behind IAP: remove the consumer's relay, apply,
   drop a file with the instance at zero.

## Validation

- [ ] `tofu test`: IAP on creates the relay and no push wake subscription; IAP off plans no change for existing consumers
- [ ] Real, behind IAP, from zero: one file wakes the instance and launches one run, with no relay outside the module
- [ ] Real: no refused deliveries on any subscription afterwards
- [ ] README: the feature's extra resources and cost behind IAP

## Risks / unknowns

- Eventarc and Workflows need their APIs enabled and their grants took minutes
  to take effect in the measured project; document the retry.
- Moving an applied consumer from its own relay to the module's must not drop
  events in between.

## Notes

(Populated during the work.)

## Follow-ups

(Populated at closeout.)
