# WhatsApp chat export → data lake, on demand (system_3 #13303)

Turn a WhatsApp chat export into one sealed `message_export` object in the data
lake, the same shape the Gmail pull writes (`docs/GMAIL_INGEST.md`), so the
chat can be asked about like the mailbox. The operator's three answers on
system_3 #13064 (c83462–c83464) set the scope:
- the chat is sealed as `high`, under its own key;
- the parser and the chat search get built;
- the photos, videos and voice notes stay in the zip on `/data` for now.

## What lives where

| thing | where | mode | in git? |
|---|---|---|---|
| the export zip, as the phone wrote it (chat text plus media) | `/data/whatsapp/<export>.zip` on the LUKS volume | 600, dir 700 | never |
| the parser | `scripts/whatsapp/whatsapp_parse.py` (standard library only; runs on the host's `python3`) | — | yes |
| the parsed chat, in clear until the ingest encrypts it | `/data/whatsapp/runs/<run_id>/messages.json` and `manifest.json` (`WHATSAPP_STAGING_DIR` or `--staging` overrides) | 600, dirs 700 | never |
| the lake KEK | off-cell (operator), typed at a hidden prompt for the ingest only | — | never |

The parser needs no KEK and makes no network call. It opens one member of the
zip, the chat text, in place. It never unpacks the zip, and it never opens a
media member.

## 1. Copy the export onto the cell

Export the chat from the phone (*Export chat*, with or without media), then from
your computer:

```bash
ssh cell 'mkdir -p -m 700 /data/whatsapp'
scp "<export>.zip" cell:/data/whatsapp/
ssh cell 'chmod 600 /data/whatsapp/*.zip'
```

Not through the Upload page: see c83012 on system_3 #13064.

## 2. Dry run: counts only

On the cell, from the deploy checkout:

```bash
python3 scripts/whatsapp/whatsapp_parse.py /data/whatsapp/<export>.zip --tz Europe/Berlin --dry-run
```

`--tz` is required: the export's times are the phone's local time with no zone,
and every date is written in UTC. Pass the zone the phone was set to (an IANA
name). The dry run writes nothing and prints one line of counts:

```
whatsapp_parse: dry run, nothing written: messages=… kind_message=… kind_system=… kind_deleted=… senders=… attachments=… omitted_media=… edited=… first=<UTC> last=<UTC> dialect=ios|android date_order=dmy|mdy
```

It never prints a name, a message or an attachment name. A failure prints the
error's class name only, never its message or a traceback. A damaged or
encrypted zip, for example, is refused as `cannot read the chat member:
BadZipFile`: copy the export again. Three other things can stop it:
- **The chat member isn't found under its usual name.** The usual names are `_chat.txt` (iOS) and `WhatsApp Chat with <name>.txt` (Android). Name it with `--member` (`unzip -l` lists the members).
- **The date order can't be detected.** No date field is over 12, and both orders run forwards in time. Pass `--date-order dmy` or `--date-order mdy`.
- **The dates contradict each other.** Read the first lines of the chat yourself, then pass `--date-order`.

## 3. Parse

The same command, without `--dry-run`:

```bash
python3 scripts/whatsapp/whatsapp_parse.py /data/whatsapp/<export>.zip --tz Europe/Berlin
```

It writes one directory, which appears only once it is complete:

```
/data/whatsapp/runs/<YYYYMMDDTHHMMSSZ>-<chat hash>/
  messages.json   {"format": "whatsapp-message-export/1", "messages": [...], "tz", "dialect", "date_order", "chat_sha256", "parsed_at"}
  manifest.json   for scripts/lake_ingest.py: dataset_id whatsapp, kind message_export, sensitivity high
```

Each message has `id, date (UTC), from, text, attachments, kind, edited`:
- `kind` is `message`, `system` (the encryption notice, joins, subject changes; `from: null`) or `deleted`.
- `attachments` lists `{name, omitted}`. A name is the media file's name inside the zip, which this export is the only place to keep. An export made without media gives `name: null, omitted: true`.
- `id` comes from the message's own content, so a later export of the same chat gives the same ids.

The summary line also names the `run_id`.

## 4. Ingest into the lake (the keyed step)

Type the KEK at a hidden prompt, then hand it to the ingest on a pipe, so it is
never in an environment or a file on disk:

```bash
read -rsp 'lake KEK: ' kek; echo
LAKE_KEK_FILE=/dev/fd/3 scripts/lake-skeleton.sh ingest /data/whatsapp/runs/<run_id>/manifest.json 3< <(printf '%s' "$kek")
unset kek
scripts/lake-skeleton.sh verify-at-rest
```

Add `--dry-run` after the manifest path to see what would load without loading
it. What lands is what a Gmail run lands:
- one `AOBJ` envelope of `messages.json`, under a fresh DEK wrapped by the KEK;
- one `asset_inventory` row (`dataset_id whatsapp`, `kind message_export`, `sensitivity high`);
- one `ingest_runs` row.

Re-ingesting the same run is a no-op, because objects are content-addressed.

Once a real ingest has succeeded, delete the clear copy:

```bash
rm -r /data/whatsapp/runs/<run_id>
```

The lake holds the envelope, and the zip on `/data` still holds the chat.

The dataset's intake record is the `whatsapp` section of
`docs/data-lake-design/DATASET_INTAKE.md`. It is `PROPOSED` until the operator
answers its affirmation block.

## What the parser reads, exactly

| line | becomes |
|---|---|
| `[31/12/2020, 21:41:05] Name: text` (iOS) | a message from `Name` |
| `31/12/2020, 21:41 - Name: text` (Android) | a message from `Name` |
| a line that does not start a message | more text for the message above it |
| Android line with no `Name:` | `system` |
| iOS text starting with U+200E that is not an attachment | `system` (its "sender" is the chat's own name, so `from` is null) |
| `This message was deleted` / `You deleted this message` | `deleted`, sender kept, no text |
| `<attached: NAME>` (iOS) / `NAME (file attached)` (Android) | an attachment named `NAME`; any caption stays as text |
| `<Media omitted>` / `image omitted`, `video omitted`, … | an attachment with no name, `omitted: true` |
| `… <This message was edited>` | the text without the marker, `edited: true` |

Dates may use `/`, `.` or `-`, two- or four-digit years, and 24-hour or 12-hour
time. The system and deleted phrases above are the English ones. An export
from a phone set to another language keeps those lines as ordinary messages,
and the dry run's `kind_system` count shows it.

`tests/whatsapp_parse_unit.sh` runs the parser's tests on synthetic exports.
