# Sweetbriar

> [!IMPORTANT]
> LLM disclosure: This codebase was written with substantial help from large language models: AI coding agents working from the [`AGENTS.md`](AGENTS.md) brief in this repo.

**Latest release:** v<!-- version -->0.1.1<!-- /version --> · [Download](https://github.com/L-K-M/Sweetbriar/releases/latest)

A native email client for macOS and [GNOME on Linux](linux/README.md)
with a shared Rust core. The Linux port is experimental.

- [research/](research/00-summary.md): the foundation research and its
  conclusions.
- [spec/](spec/README.md): the specification the implementation is built
  against.
- [plan/](plan/README.md): the step-by-step implementation plan.

## Build and install

On an Apple silicon Mac with Xcode, [rustup](https://rustup.rs) and
XcodeGen (`brew install xcodegen`):

```sh
scripts/build.sh            # build Sweetbriar.app into dist/
scripts/build.sh --install  # also install it into /Applications
```

`--install` quits a running Sweetbriar first and reopens it afterwards.
The first time, macOS asks whether your terminal may control Sweetbriar
so it can ask it to quit. `SWEETBRIAR_APPLICATIONS_DIR=~/Applications`
installs there instead. `scripts/build.sh --help` lists the other
options. Builds are signed ad hoc, not notarized.

The build script puts rustup's tools (`${CARGO_HOME:-~/.cargo}/bin`)
first on PATH so the repository's `rust-toolchain.toml` applies even
when Homebrew Rust is installed.

## Microsoft 365 mail

Choose **File → Add Microsoft 365 Account…** for a work or school
mailbox in the Microsoft public cloud. Sweetbriar connects to Exchange Online
directly through Microsoft Graph, including when IMAP is disabled.

Choose **Sign In** and pick your account on Microsoft’s page. It opens in
your default browser. If the browser then asks whether to open Sweetbriar,
allow it. This pilot saves the refresh token in the Mac’s login keychain
under a separate Microsoft 365 service. Access tokens stay in memory.

**If Microsoft asks for an administrator’s approval**, send your
administrator [this approval link](https://login.microsoftonline.com/organizations/v2.0/adminconsent?client_id=b27154b6-7506-48c5-896c-29df2a123f97&redirect_uri=ch.lkmc.sweetbriar://auth&scope=offline_access%20https://graph.microsoft.com/User.Read%20https://graph.microsoft.com/Mail.ReadWrite%20https://graph.microsoft.com/Mail.Send).
It allows Sweetbriar for the whole organization, with the delegated
permissions `User.Read`, `Mail.ReadWrite`, `Mail.Send` and
`offline_access`. Each person still signs in and reaches only their own
mail. Afterwards the browser may say that it can’t open the address; the
approval is saved all the same. Then sign in again.

**If your organization prefers its own app registration**, an administrator
registers a [mobile and desktop application](https://learn.microsoft.com/en-us/entra/identity-platform/how-to-add-redirect-uri)
in Microsoft Entra with the redirect URI `ch.lkmc.sweetbriar://auth`, the
same four permissions and no client secret. Turn on **Use my
organization’s own app registration** and enter its directory (tenant) ID
and application (client) ID.

Sweetbriar downloads mail for offline reading and search. It checks for
changes every five minutes while running. It picks up moves, read status and
stars from Microsoft. The archive retains downloaded originals after
remote removal. Archive, Move to Trash, Move to Folder, read status, stars
and Undo sync back to Microsoft 365.

**If you already added this mailbox**, add it again and sign in to grant
filing and sending permissions. Choose your primary Microsoft 365 address
in **From** to send. The Out Box supports Undo Send
and scheduled sends. Microsoft saves the sent copy. Accepted means Microsoft
took the message for processing. If the outcome is unknown, check **Sent
Items** before choosing **Send Again** to avoid a duplicate.

Pause or resume in **Settings → Accounts**. To renew access, add the same
mailbox again, with your organization’s registration if it uses its own.
Its local mail and account stay in place.

## Import account settings

Choose **File → Import Accounts…** to bring over IMAP settings from
MailMaven, Apple Mail or Thunderbird, and Microsoft 365 accounts from
MailMaven. Sweetbriar can look for MailMaven’s backup on this Mac, or
you can choose `SettingsBackup/MailAccounts.plist` from
another copy of your MailMaven library. For Apple Mail, open Mail first
and allow access when macOS asks.

Review the server, username and primary address for each account.
Enter a password or app password and choose **Add Account** to connect.
For an Exchange account in Microsoft 365 choose **Sign In…** and sign in as
described under [Microsoft 365 mail](#microsoft-365-mail).
Sweetbriar can’t connect to an organization’s own Exchange server or to
personal Outlook.com accounts.
Sweetbriar skips unsupported accounts and marks addresses already set up.
It doesn’t copy passwords, sign-in tokens or messages from the other app.
Use **File → Import…** for message archives.

## Licence

Sweetbriar's own code is available under the [Unlicense](LICENSE)
(public domain) or [0BSD](LICENSE-0BSD), your choice. 0BSD covers places
where a public-domain dedication may not be recognised. The project
doesn't accept contributions; you're free to fork it.

The macOS app bundles third-party Rust crates, SQLite (public domain)
and the Rust standard library, which keep their own licences. Some of
the crates, among them UniFFI, `cssparser` and `selectors`, are under
the MPL-2.0; [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md) names each
crate's version and source. The notices ship in
`Sweetbriar.app/Contents/Resources` and at the DMG root as
`THIRD_PARTY_NOTICES.md`, which cargo-about generates from `Cargo.lock`
and CI checks for drift, and `Rust-Licenses.html`, the Rust standard
library's notices from the pinned toolchain.
