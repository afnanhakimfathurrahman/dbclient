# DB Client

One desktop app for your SQL and NoSQL databases. Query, browse and edit
PostgreSQL, MySQL, MariaDB, ClickHouse, MongoDB and Redis from one fast,
native app, with no account, no cloud and no server in between.

**Website and downloads: <https://dbclient.is-my.app>**

> The builds are not yet signed, so Windows and macOS warn
> you the first time you open the app (see [Install](#install)).

## Features

- **SQL editor with autocomplete.** Suggests tables, columns, schemas and
  keywords from your live schema, resolves aliases, and quotes names
  correctly for each database. Ctrl+N (Cmd+N) opens a new editor.
- **Ask AI.** Describe a query in plain words and get SQL for your schema,
  or have the last error fixed. Bring your own provider: OpenAI, Anthropic,
  Google Gemini, OpenRouter, Groq, DeepSeek, a local model with Ollama, or
  any OpenAI-compatible server. Off until you set it up; only your request,
  the current query and schema names are sent, never row data, and the SQL
  is inserted for you to review, not run.
- **Database navigator.** Schemas, tables, views, functions, sequences and
  more, in a tree grouped like DBeaver.
- **Edit data in the grid.** Change cells, add and delete rows, review the
  changes, then save them in one transaction or revert.
- **Table inspector.** Data preview with an adjustable row limit (20 by
  default), columns, constraints, indexes, triggers and DDL.
- **Filter table data.** Type a WHERE condition (and optionally ORDER BY)
  above the grid, with column and keyword autocomplete, or right-click a
  cell to filter by its value, without writing the full query.
- **Schema editing.** Dialogs for columns, constraints, indexes and triggers
  that show the SQL before it runs (PostgreSQL).
- **Export.** Query results, table data and MongoDB documents as CSV, TSV,
  JSON, Markdown or SQL INSERT statements. Choose the loaded rows or every
  row: a full export runs the query again (read-only queries only) and
  streams rows to the file, so large tables never have to fit in memory.
- **Sessions and locks.** Lists the server's sessions with what they run,
  highlights sessions waiting on locks and the ones blocking them, and
  cancels a query or kills a session to release its locks (PostgreSQL,
  MySQL; running queries on ClickHouse).
- **MongoDB.** A Compass-style document view with an expandable JSON tree;
  edit documents in mongosh syntax and only the changed fields are saved.
- **MongoDB query editor.** Write native mongosh queries
  (`db.users.find({…}).sort({…}).limit(20)`, `aggregate`, `countDocuments`,
  `distinct`, inserts, updates, deletes, `runCommand`) with autocomplete for
  collections, methods, operators and field names. New editors start from a
  full query template.
- **Redis.** Key browser for strings, hashes, lists, sets, sorted sets and
  streams, plus a command console.
- **Private by design.** The app connects straight to your database.
  Passwords are kept in the system keychain (Keychain, Windows Credential
  Locker, libsecret), and so are AI provider keys.
- **Themes.** VS Code Dark, GitHub Dark, Dracula and VS Code Light.

## Supported databases

| Database | Support |
|---|---|
| PostgreSQL | Full, including schema editing |
| MySQL, MariaDB | Query, browse, edit rows |
| ClickHouse | Over HTTP(S), with query cancel |
| MongoDB | Including Atlas (`mongodb+srv://`) |
| Redis | Standalone servers, with TLS |

All drivers are built in. You can paste a connection URL (for example
`postgres://user@host:5432/db`) to fill in the connection form.

## Install

Download the file for your system from the
[latest release](https://github.com/afnanhakimfathurrahman/dbclient/releases/latest).
### Windows 10 / 11 (64-bit)

1. Download `db-client-windows-x64-setup.exe` and run it. It installs for
   your account only (no administrator rights needed) and adds DB Client to
   the Start menu.
2. If SmartScreen says it protected your PC, click **More info**, then
   **Run anyway**.

Uninstall it from **Settings → Apps**. For a portable copy instead, extract
`db-client-windows-x64.zip` anywhere and run `DB Client\db_client.exe`.

To build the installer locally (needs [Inno Setup 6](https://jrsoftware.org/isinfo.php)):

```sh
cd app
flutter build windows --release
iscc /DAppVersion=0.1.0 windows\installer\db-client.iss   # -> build\installer\
```

### macOS 12 or later (Apple silicon and Intel)

1. Download `db-client-macos.zip`, unpack it and drag **DB Client** into
   **Applications**.
2. The app isn't notarized yet, so clear the download block once:

   ```sh
   xattr -dr com.apple.quarantine "/Applications/DB Client.app"
   ```

   Or open it once, then click **Open Anyway** in
   **System Settings → Privacy & Security**.

### Linux (x64)

```sh
# Libraries the app uses (most desktops already have them)
sudo apt install libgtk-3-0 libsecret-1-0 libegl1 libgles2   # Debian / Ubuntu
sudo dnf install gtk3 libsecret libglvnd-egl libglvnd-gles  # Fedora

curl -LO https://github.com/afnanhakimfathurrahman/dbclient/releases/latest/download/db-client-linux-x64.tar.gz
tar -xzf db-client-linux-x64.tar.gz -C ~/.local/share
~/.local/share/db-client/db_client
```

Saved passwords use your desktop's keyring (GNOME Keyring or KWallet).

### Android 7.0 or later

Download `db-client-android.apk` on the phone, open it and allow installing
from that source when asked. That APK is for 64-bit ARM, which nearly every
phone is; older 32-bit phones need `db-client-android-arm32.apk`, and x86_64
emulators `db-client-android-x86_64.apk`. If Android says the package is
invalid, the download was cut short: compare it with `SHA256SUMS.txt` on the
release page and download it again. Release APKs are signed with the key named in
`app/android/key.properties` (not committed); keep that key, since updates
must be signed with the same one.

## Build from source

You need [Flutter](https://docs.flutter.dev/get-started/install) 3.47 or
later and the desktop toolchain for your system.

```sh
git clone https://github.com/afnanhakimfathurrahman/dbclient.git
cd db-client/app
flutter pub get
flutter run -d windows   # or macos, linux
```

See [`app/README.md`](app/README.md) for tests and platform notes, and
[`TECH_SPEC.md`](TECH_SPEC.md) for the design.

## Releases

Builds are published as releases of this repo, and the website lives in
[`docs/`](docs).

- **CI** (`.github/workflows/ci.yml`): analyzer and tests on every push to
  `main` and every pull request.
- **Release** (`.github/workflows/release.yml`): builds Windows (installer
  and zip), macOS, Linux and Android, then publishes them as a release.
  Set `version:` in `app/pubspec.yaml`, commit, and push
  a matching tag:

  ```sh
  git tag v0.2.0
  git push origin v0.2.0
  ```

  Actions → Release → **Run workflow** builds everything without
  publishing (the files are kept as the run's artifacts). The secrets it
  needs are listed at the top of the workflow.

Without GitHub Actions, `scripts/build-release.ps1` builds Windows, Linux
and Android locally into `binary/`.

The website is `docs/index.html`, served by GitHub Pages from the `docs/`
folder of `main`.

## License

[MIT](LICENSE)

## Code signing policy

Free code signing on Windows is provided by [SignPath.io](https://about.signpath.io),
certificate by [SignPath Foundation](https://signpath.org).

- Committers and reviewers: [kamaludin68](https://github.com/kamaludin68),
  [afnanhakimfathurrahman](https://github.com/afnanhakimfathurrahman)
- Approvers: [afnanhakimfathurrahman](https://github.com/afnanhakimfathurrahman)

Every signed release is built by the GitHub Actions workflow in this repository
from a tagged commit.

### Privacy policy

This program will not transfer any information to other networked systems
unless specifically requested by the user or the person installing or
operating it. Database connections go only to the servers you configure, and
AI features send data only to the AI provider you choose and enter a key for.
