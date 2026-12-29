# Courier Server contracts

Open **My account → Apps** on your Courier Server. Enter its HTTPS origin in Courier or scan the server QR code on iPhone. The code contains the origin only. For server setup, see [Running Courier](https://github.com/alexlmiller/courier-server/blob/main/docs/run.md#clients). For app signing and local tests, see the [development guide](development.md).

## Discovery and sign-in

- Serve `/.well-known/jmap` and OAuth authorization server metadata from the same origin. Native sign-in uses dynamic client registration, PKCE S256 and refresh tokens. The server must accept the signed build’s callback scheme. For Cloudflare Access, enable device enrollment and grant provisioning on the server.
- The JMAP Session supplies the API and transfer URLs, account IDs and supported extensions. Keep the capability identifiers in [Session.swift](../Sources/MailCore/JMAP/Session.swift) unchanged on custom domains. Their namespace identifies the wire format. Network requests go to the configured server.
- Evaluate `accountCapabilities` for the selected mailbox. Keep each login and mailbox’s mail, pending work and cursors separate. A Session change can revoke a single share without signing out its owner.

## Shared stacks

Each shared inbox appears as one split next to your own. Select it to see all incoming
mail for that address. Check **From** when you compose or reply.

- Under **Settings → Splits → Shared inboxes**, rename, hide or reorder shared splits.
  Use **Add Shared Split** to show a specific split from a shared inbox. These choices stay on this device.
- Read status, stars and dismissals sync for you. **Unseen** means nobody has read the latest
  incoming message. **Tagged you** lasts until you dismiss the thread. New mail brings a
  thread back for everyone. A mention brings it back for the tagged member.
- **Internal notes** are visible to all members and agents with note access. Organize and
  Send members can post and tag people. Check the names before posting. Notes never go
  to email recipients. Pending notes survive a restart.

## Shared mail and sending

| Server signal | Client behavior |
| --- | --- |
| `urn:ietf:params:jmap:mail` | Use the primary mail account for personal mail. Offer other nonpersonal mail accounts as shares. Honor `isReadOnly` and `Mailbox.myRights`. |
| `urn:ietf:params:jmap:websocket` | Use the login’s connection for personal and shared mail. Route each `StateChange.changed` entry by account ID. Catch up on reconnect. |
| Shared role `read`, `organize` or `send` | Readers can view mail and update their personal state when collaboration is available. Organizers can change mail and save drafts. Sending also requires `maySubmit`, submission, and `outbound.sharedDraftKey` for shared drafts. Personal settings, triage, calendar and push stay scoped to accounts advertising them. |
| `outbound.senderAccess` | Call `Sender/get` for this `accountId`. Use `list` and `addresses` for From choices, `primary` for the default, `granted` for grants and `sendEnabled` for submission availability. An old Identity can survive removal of a sending grant. |
| `collaboration` | Enable [shared stacks](#shared-stacks) with independent read, star and dismissal state. Refresh notes and mentions with Email changes. Use the signed-in member and the selected mailbox for pending notes. |
| `activity` | Read `Activity/query` after the last `seq` per member and mailbox. With `draftEdits`, link each revision to the draft it replaces and identify its cleanup. An accepted submission confirms a send. |
| `outbound` | Preserve the send intent and `idempotencyKey` across reconnects. Use `idempotencyAliases` only for identical content. Show `sendState` and `sendError`. Never automatically resend an unknown submission. |

The server defines these operations in `src/household/shared.ts`, `src/jmap/submission.ts`, `docs/extensions/activity.md`, `docs/extensions/collaboration.md` and `docs/extensions/outbound.md`.

## Settings and sorting

Read and write `Setting` with account scope. Use the collection’s `state` for `ifInState`. A split classification version cannot substitute for that state.

- Prefer `server.splits`, then legacy `courier.lanes`, then `Triage/classifications.splits`. A saved `[]` means no configured splits. Loading a mailbox does not publish a starter list. `starterVersion` and `presets` identify available server templates. Keep disabled entries and per-device presentation. Compute Other locally.
- **Always include** and **Never include** use the category’s existing `overrides.always` and `overrides.never` expressions. The first eligible match sets the category. A veto applies only to its split. Display rules can overlap, with Important taking priority.
- Preview with `Triage/previewSplits` and `device` set to `mac` or `iPhone`. Sample counts are per message. `Triage/retriage` on a versioned Courier Server leaves mail in place. Older servers can route eligible newsletters during re-sorting.
- `server.routingRules` controls forwarding and disposal. An explicit move or review answer can trigger an enabled newsletter rule. Offer daily review only with `triage.splitReview` or a cached batch. Hosted processing requires both deployment support and `server.hostedProcessing` consent.
- See `docs/extensions/settings.md` and `docs/extensions/triage.md` in Courier Server for validation, review, digest and hosted processing behavior.

## Orders and deliveries

- Courier Server supplies a versioned order in each linked Email’s `triage.order`. Use the account-local order ID across threads and the highest revision for shipment details. A list of possible order numbers never establishes membership. Unlinked messages stay in their usual lists.
- Commerce shows linked inbox mail in Orders and deliveries. Other splits, folders and search keep their normal behavior. Unread comes from `$seen`. Select the merchant for the order number, confirmation and device-local nickname. Select a package for tracking, estimates and history.
- Archive moves the displayed order’s Inbox messages to Archive. Move to Inbox restores its archived messages. Both actions support Undo and leave other labels, Trash and unrelated messages alone. New inbox mail reopens an order.
- Sync uses `Email/changes` for membership and status changes. For existing caches whose older client may have consumed those changes, the selected account’s `triage.orders` flag enables a one-time metadata refresh of up to 1,000 Commerce emails from the last 30 days, at most 100 per sync.

## Push and calendar

Check the selected account’s `apns` capability before registering `PushDevice`. Encrypted delivery requires `encrypted: true`, the advertised route, a matching signing entitlement, the app’s `bundleId`, `environment`, `deviceToken` and recipient `publicKey`.

| Build mode | Required server configuration |
| --- | --- |
| `off` | No registration. Mail sync works independently of push. |
| `direct` | `direct: true`. Configure your signing team’s APNs credentials and allow the app topic in `server.apnsBundleIds`. |
| `relay` | `relay: true`. Configure the publisher relay on the server. Only the official production app topic can use it. |

When `calendar.feedCreationId` is available, new subscriptions carry a stable `creationId`. Older servers use `ifInState` alone. If a reply is lost and the collection changed, check the subscription list before adding again.

A sealed notification carries `recipient`, `ephemeral` and `sealed`. The device decrypts the envelope before looking up the message or event. Keep the generic alert when the device cannot resolve the recipient. Calendar sync uses CalDAV discovery and the account’s device credential. Check `calendar.eventAlerts` before setting `PushDevice.eventAlerts` and `calendar.feeds` before managing subscribed calendars.

See Courier Server’s `docs/extensions/apns.md`, `src/push/envelope.ts` and `docs/extensions/calendar.md`. Additional account capabilities include `snooze`, `tracking` and `unsubscribe`. Their wire contracts are in the matching files under `docs/extensions/`.
