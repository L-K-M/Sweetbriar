# Microsoft 365 mail

Exchange Online tenants can disable IMAP. Sweetbriar connects directly to
Microsoft Graph v1.0 in the public cloud for a work or school account.
The archive supports offline reading, search, filing, flags and sending.
It never permanently deletes mail.

## Sign-in and credentials

Sweetbriar has its own Entra registration, a public client for work and
school accounts of any organization with the redirect address
`ch.lkmc.sweetbriar://auth`. The app carries its application (client) ID,
which names the app and is no secret. Sign in at the shared
`organizations` address, then read the tenant's ID from Graph's
`/organization`, for which User.Read is enough. An organization may
require its own registration instead: the user then enters its tenant and
application IDs and signs in at that tenant's address.

Use the system authentication session and authorization code flow with
fresh random state and S256 PKCE. macOS runs that session in Safari when
the default browser doesn't declare support for it, as a browser chooser
doesn't. Open the page there as an ordinary link instead: the reply is
then a URL that macOS opens with Sweetbriar. Any website or app can open
such a URL, so only the sign-in that sent its state receives it, and any
other is ignored without ending a sign-in. Keep to the session when macOS
would open the reply with another copy of the app. A browser doesn't tell
when the user closes a link's page, so offer to open it again.

For an account imported from another app (spec/08), and for one that signs
in again, show its address and pass it as `login_hint`; otherwise ask Microsoft's page to offer a choice of accounts.
For an existing account, the same sheet is offered from Settings, Activity
and the account's sidebar context menu. It says that it is signing in to
Microsoft 365 rather than adding an account.
Reject malformed or mismatched callbacks. Microsoft puts a slash after the
registered address. Request delegated User.Read, Mail.ReadWrite, Mail.Send
and offline_access. No client secret.
Check /me and Inbox access before connecting. Bind the account to the
tenant and directory object ID, including after refresh. Signing in again
to the same mailbox resumes it without duplicating the account.

The core exchanges codes and rotates refresh tokens. Use the platform
secret store for refresh tokens. The unprovisioned macOS pilot uses
spec/10's login Keychain exception. An Apple Development signature alone
returned missing entitlement (-34018) on a synthetic write. Use a
separate service for Graph, keyed by local account ID. Replacing the app
registration must reuse the same Keychain item.
Disclose the login Keychain before sign-in and in Settings. Do not
switch stores on error. Retire this exception with the other pilot
signing work in M6.5. Keep access tokens in memory. Never
log codes, tokens, cursor URLs or message content. Use platform TLS
verification with fixed Microsoft hosts and no redirects. Validate the
origin of every continuation before attaching a bearer token. Bound
response sizes and deadlines: one for an answer's head, one for each
wait for a piece of its body, and one generous budget for the whole
body, 30 minutes, so that a message at the size limit lands on a slow
link while a connection that only trickles holds no account. A revoked
grant or unavailable credential pauses the account with recovery
guidance.

Tell what only an administrator can resolve from what signing in again
resolves: the sign-in codes 50105 (the user isn't assigned to the app),
90093, 90094 and 90095 (its permissions need an administrator) and
900941 (Microsoft rates the app as risky). Read them from the token
endpoint's `error_codes` and from the start of the callback's
`error_description` (`AADSTS…`), and show none of the server's text. The
account then waits for the administrator's approval and offers sign in
again. A declined consent (65004) can also mean that the user has just
asked for approval, so say both. By Microsoft's current default users
can't grant an app access to their mail themselves unless Microsoft lists
the app by name, so say before sign-in that approval may be needed.

## Retrieval and persistence

Use the existing per-account worker lifecycle, including pause, resume,
shutdown and restore. Discover folders and track changes per folder via
Graph message delta. Follow opaque next links and persist the next or
delta link only after committing the page's messages. Restart an expired
cursor without duplicating messages. Honor throttling. Use immutable IDs
on every mail request. Fetch MIME via the message's /$value endpoint,
publish it through the object store, parse and index as received mail.
Deduplicate by account and case-sensitive message ID. Reflect moves and
read/star state from Graph. Preserve the archived copy when a remote
message disappears.

After the first listing a change may name only the properties that
changed. Keep the stored value of every property it leaves out. For a
message the archive lacks, read its flags by ID before the MIME fetch.
Graph reports a lost delta link with 410 or another 4xx status whose
error code is `syncStateNotFound`, `syncStateInvalid` or
`resyncRequired`. All of them restart the folder's listing. Read only
the code from an error body, and bound the read.

A search folder (`@odata.type` `#microsoft.graph.mailSearchFolder`) shows
messages that live in other folders, and an archived message has one
place, so it isn't synced. One that was synced as a folder before becomes
a `virtual` mailbox, and the account's folders are listed from the start
once, which puts its messages back; the records of what it couldn't
deliver go, as that listing makes them again. A hidden folder (`isHidden`) isn't
synced either. A folder the folder delta removes becomes `gone`: its
archived messages stay, its records of undelivered messages go, and no
later sync asks for it.

One message or folder must not stop the account. A 403 on /me or the
Inbox pauses the account. A 403 or a 404 on another folder leaves that
folder as it is until the next sync, and so does a listing of it that
can't be used. An item without a usable ID is passed over. A folder's name is only
shown: control characters become spaces, it keeps 255 characters, and
one with nothing to show is "Unnamed folder". A message whose MIME fetch
gets a 403 or an unusable answer, or exceeds the download limit, is
recorded in `graph_unfetched` in the same way that a stored one is
committed: before the folder's link advances. Ask for a refused message again after 1 h, then 4 h, 16 h and
every 24 h. A message over the limit is not asked for again. The record
goes when the message is stored, moves out of the folder or is gone.
The account's worker outlives a failed read of its own row and tries
again after 5 s.
Account health counts the records and Activity shows the count.

## Filing and flags (G3)

Request Mail.ReadWrite for filing and Mail.Send for submission. Existing read-only accounts retain
retrieval and must sign in again to enable writes. Check the actual
token scopes and store the grant at sign-in (migration 46). Discover
Archive, Deleted Items, Sent Items and Drafts by well-known ID.

Use the existing durable intents and Undo for read, star, archive, move
and move to Trash. Never rely on a display name or a cross-account ID.
Keep the one occurrence, its original and pending changes during sync.
Recheck the generation and live immutable ID before applying an intent.
Patch only the requested flag. Move only from the expected folder.
Already applied means success. A conflicting location, a missing target
or denied permission must surface for review. Reconcile interrupted
operations by reading first. Respect throttling and account pause.
No label operations, expunge or permanent deletion.

## Sending (G4)

Add Mail.Send to the sign-in request. Use only the signed-in mailbox's
verified primary address from /me. Keep the Out Box, recipient checks,
Undo Send, scheduling, explicit reauthorization after a route change and
the unknown-outcome rules of spec/05. Submit frozen MIME through
/me/sendMail with Bcc recipients restored only on the wire. Microsoft
saves the Sent copy. Commit the request boundary before submission.
202 means accepted for processing. A crash after that boundary or an
ambiguous response must never cause automatic resubmission.
A definite refusal is visible in the Out Box. Never log mail or tokens.

The two steps cover independent durable workers and their synthetic
tests (estimated 900 lines for filing and 950 for submission, over
1,450 together). Check retries, undo, context changes and interruption
with synthetic data. Live writes require the owner's separate approval
of a test mailbox, messages, destinations and recipients.

[Update](https://learn.microsoft.com/en-us/graph/api/message-update)
· [Move](https://learn.microsoft.com/en-us/graph/api/message-move)
· [Send](https://learn.microsoft.com/en-us/graph/api/user-sendmail)

## Account registration

Schema 42 adds `graph_unfetched`. Schema 41 adds kind graph, provider microsoft_graph, graph_fetch provenance,
the account registration and per-mailbox cursors. Use the usual snapshot,
foreign key and integrity checks when rebuilding constrained tables.
The only new service command connects an account using an authorization
code and verifier. It returns the local account ID and supports receipt
replay. In the Mac app offer Microsoft 365 in account setup and explain
the requested permissions before opening sign-in.

## Implementation and qualification

G1 covers the L5 Graph transport and persistence. G2 connects the worker,
service, bindings and app. These are stacked because the transport, SQL
migration, worker and native sign-in with tests are estimated at 1,900
changed lines. Test with synthetic responses and archive data, including
hostile links, failures, replay, account isolation and callback validation.
Live qualification requires owner sign-in to an approved test mailbox with
IMAP disabled. Check initial and subsequent sync, search, offline reading,
pause, restart and reauthorization. Record results separately.

[Authorization](https://learn.microsoft.com/en-us/entra/identity-platform/v2-oauth2-auth-code-flow)
· [Browser support](https://developer.apple.com/documentation/authenticationservices/supporting-single-sign-on-in-a-web-browser-app)
· [Organization](https://learn.microsoft.com/en-us/graph/api/organization-list)
· [Consent policies](https://learn.microsoft.com/en-us/entra/identity/enterprise-apps/manage-app-consent-policies)
· [Sign-in codes](https://learn.microsoft.com/en-us/entra/identity-platform/reference-error-codes)
· [Search folders](https://learn.microsoft.com/en-us/graph/api/resources/mailsearchfolder)
· [Delta](https://learn.microsoft.com/en-us/graph/delta-query-messages)
· [IDs](https://learn.microsoft.com/en-us/graph/outlook-immutable-id)
· [MIME](https://learn.microsoft.com/en-us/graph/api/message-get)
