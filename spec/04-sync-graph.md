# Microsoft 365 mail

Exchange Online tenants can disable IMAP. Sweetbriar connects directly to
Microsoft Graph v1.0 in the public cloud for a work or school account.
This is a read-only source for the archive. The initial release includes
sign-in, background retrieval, folders, offline reading and local search.
It never sends, edits or deletes mail on Microsoft 365.

## Sign-in and credentials

The owner supplies the tenant and application (client) UUIDs of an Entra
public client registered for `ch.lkmc.sweetbriar://auth`. Use the system
authentication session and authorization code flow with fresh random
state and S256 PKCE. Reject malformed or mismatched callbacks. Request
only delegated User.Read, Mail.Read and offline_access. No client secret.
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
response sizes and deadlines. A revoked grant or unavailable credential
pauses the account with recovery guidance.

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
message disappears. Sending and local commands that mutate the server
are unavailable.

Schema 41 adds kind graph, provider microsoft_graph, graph_fetch provenance,
the account registration and per-mailbox cursors. Use the usual snapshot,
foreign key and integrity checks when rebuilding constrained tables.
The only new service command connects an account using an authorization
code and verifier. It returns the local account ID and supports receipt
replay. In the Mac app offer Microsoft 365 in account setup and explain
the read-only scope before opening sign-in.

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
· [Delta](https://learn.microsoft.com/en-us/graph/delta-query-messages)
· [IDs](https://learn.microsoft.com/en-us/graph/outlook-immutable-id)
· [MIME](https://learn.microsoft.com/en-us/graph/api/message-get)
