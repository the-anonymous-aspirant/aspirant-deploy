"""Unit test for scripts/whatsapp/whatsapp_parse.py (system_3 #13303). No network.

Every chat here is synthetic: invented people (Ada Example, Bo Sample, Cy
Placeholder) saying invented things, laid out as the two WhatsApp export
dialects lay a chat out. No line comes from a real export. The zips are built
in a temporary directory by the tests themselves.

Runs on the host's python3 (tests/whatsapp_parse_unit.sh): the parser needs
nothing outside the standard library.
"""
from __future__ import annotations

import contextlib
import io
import json
import os
import stat
import sys
import tempfile
import unittest
import zipfile
from datetime import datetime, timezone
from pathlib import Path
from unittest import mock
from zoneinfo import ZoneInfo

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent / "scripts" / "whatsapp"))

import whatsapp_parse as wp  # noqa: E402

LRM = "‎"
NNBSP = " "
BERLIN = ZoneInfo("Europe/Berlin")

#: iOS, day-first, 24-hour, four-digit years. Winter (UTC+1) then summer (UTC+2).
IOS_CHAT = "\n".join(
    [
        f"[03/01/2021, 09:00:00] Test Group: {LRM}Messages and calls are end-to-end encrypted.",
        "[03/01/2021, 09:01:15] Ada Example: Morning, the kettle is on",
        "[03/01/2021, 09:02:00] Bo Sample: First line of a long one",
        "second line of it",
        "",
        "fourth line, after a blank",
        f"[03/01/2021, 09:03:00] Ada Example: {LRM}<attached: 00000001-PHOTO-2021-01-03-09-03-00.jpg>",
        f"[03/01/2021, 09:04:00] Bo Sample: {LRM}This message was deleted.",
        f"[03/01/2021, 09:05:00] Test Group: {LRM}Ada Example added Cy Placeholder",
        f"[03/01/2021, 09:06:00] Cy Placeholder: {LRM}image omitted",
        f"[15/07/2021, 18:30:00] Ada Example: Typo fixed now {LRM}<This message was edited>",
    ]
)

#: Android, month-first, 12-hour with a narrow no-break space, two-digit years.
ANDROID_CHAT = "\n".join(
    [
        "12/31/20, 9:41" + NNBSP + "PM - Messages and calls are end-to-end encrypted. Tap to learn more.",
        "12/31/20, 9:42" + NNBSP + "PM - Ada Example: Nearly midnight here",
        "12/31/20, 11:59" + NNBSP + "PM - Bo Sample: IMG-20201231-WA0001.jpg (file attached)",
        "a caption under the picture",
        "1/1/21, 12:00" + NNBSP + "AM - Cy Placeholder: <Media omitted>",
        "1/1/21, 12:05" + NNBSP + "AM - Ada Example: You deleted this message",
        "1/1/21, 12:06" + NNBSP + "AM - Bo Sample changed the group description",
    ]
)

#: Every invented string a printed line must never contain.
SECRETS = [
    "Ada Example", "Bo Sample", "Cy Placeholder", "Test Group", "kettle",
    "long one", "PHOTO-2021", "IMG-20201231", "caption", "Typo", "midnight",
]


def make_zip(directory: Path, members: dict[str, str | bytes], name: str = "export.zip") -> Path:
    path = directory / name
    with zipfile.ZipFile(path, "w", zipfile.ZIP_DEFLATED) as archive:
        for member, body in members.items():
            archive.writestr(member, body.encode("utf-8") if isinstance(body, str) else body)
    os.chmod(path, 0o600)
    return path


def args(zip_path: Path, staging: Path, *extra: str):
    return wp.build_parser().parse_args(
        [str(zip_path), "--tz", "Europe/Berlin", "--staging", str(staging), *extra]
    )


class TempDir(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory()
        self.dir = Path(self._tmp.name)
        self.staging = self.dir / "staging"

    def tearDown(self) -> None:
        self._tmp.cleanup()


class TestIosDialect(unittest.TestCase):
    def setUp(self) -> None:
        self.parsed = wp.parse_chat(IOS_CHAT, BERLIN)
        self.messages = self.parsed["messages"]

    def test_the_dialect_and_a_day_first_order_are_detected(self) -> None:
        self.assertEqual(self.parsed["dialect"], wp.IOS)
        self.assertEqual(self.parsed["date_order"], wp.DMY)  # 15/07 has a first field over 12
        self.assertEqual(len(self.messages), 8)

    def test_the_encryption_notice_and_a_join_are_system_lines_with_no_sender(self) -> None:
        for index in (0, 5):
            self.assertEqual(self.messages[index]["kind"], "system")
            self.assertIsNone(self.messages[index]["from"])
        self.assertEqual(self.messages[5]["text"], "Ada Example added Cy Placeholder")

    def test_a_message_with_a_sender_in_winter_time_is_utc_plus_one(self) -> None:
        message = self.messages[1]
        self.assertEqual(
            (message["from"], message["kind"], message["date"]),
            ("Ada Example", "message", "2021-01-03T08:01:15Z"),
        )
        self.assertEqual(message["text"], "Morning, the kettle is on")

    def test_a_multi_line_message_keeps_every_line_and_the_blank(self) -> None:
        self.assertEqual(
            self.messages[2]["text"],
            "First line of a long one\nsecond line of it\n\nfourth line, after a blank",
        )

    def test_an_attachment_keeps_its_name_and_no_text(self) -> None:
        message = self.messages[3]
        self.assertEqual(
            message["attachments"],
            [{"name": "00000001-PHOTO-2021-01-03-09-03-00.jpg", "omitted": False}],
        )
        self.assertEqual((message["kind"], message["text"]), ("message", ""))

    def test_a_deleted_message_keeps_its_sender_and_no_text(self) -> None:
        message = self.messages[4]
        self.assertEqual((message["kind"], message["from"], message["text"]), ("deleted", "Bo Sample", ""))

    def test_omitted_media_is_an_attachment_with_no_name(self) -> None:
        message = self.messages[6]
        self.assertEqual(message["attachments"], [{"name": None, "omitted": True}])
        self.assertEqual((message["kind"], message["from"]), ("message", "Cy Placeholder"))

    def test_the_edited_marker_is_removed_and_recorded_in_summer_time(self) -> None:
        message = self.messages[7]
        self.assertEqual((message["text"], message["edited"]), ("Typo fixed now", True))
        self.assertEqual(message["date"], "2021-07-15T16:30:00Z")  # UTC+2

    def test_ids_are_unique_and_the_same_on_a_second_parse(self) -> None:
        ids = [m["id"] for m in self.messages]
        self.assertEqual(len(set(ids)), len(ids))
        self.assertEqual(ids, [m["id"] for m in wp.parse_chat(IOS_CHAT, BERLIN)["messages"]])


class TestAndroidDialect(unittest.TestCase):
    def setUp(self) -> None:
        self.parsed = wp.parse_chat(ANDROID_CHAT, BERLIN)
        self.messages = self.parsed["messages"]

    def test_the_dialect_and_a_month_first_order_are_detected(self) -> None:
        self.assertEqual(self.parsed["dialect"], wp.ANDROID)
        self.assertEqual(self.parsed["date_order"], wp.MDY)  # 12/31 has a second field over 12
        self.assertEqual(len(self.messages), 6)

    def test_a_line_with_no_sender_is_a_system_line(self) -> None:
        for index in (0, 5):
            self.assertEqual((self.messages[index]["kind"], self.messages[index]["from"]), ("system", None))

    def test_twelve_hour_times_and_two_digit_years_convert_to_utc(self) -> None:
        self.assertEqual(self.messages[1]["date"], "2020-12-31T20:42:00Z")  # 9:42 PM, UTC+1
        self.assertEqual(self.messages[3]["date"], "2020-12-31T23:00:00Z")  # 12:00 AM on 1/1/21

    def test_a_file_attached_line_gives_the_name_and_the_caption_stays_text(self) -> None:
        message = self.messages[2]
        self.assertEqual(message["attachments"], [{"name": "IMG-20201231-WA0001.jpg", "omitted": False}])
        self.assertEqual(message["text"], "a caption under the picture")

    def test_media_omitted_and_you_deleted(self) -> None:
        self.assertEqual(self.messages[3]["attachments"], [{"name": None, "omitted": True}])
        self.assertEqual((self.messages[4]["kind"], self.messages[4]["from"]), ("deleted", "Ada Example"))


class TestDateOrder(unittest.TestCase):
    def test_with_no_field_over_12_the_order_that_never_goes_backwards_wins(self) -> None:
        # Day-first reads 1, 3, 10 February then 2 March: in order. Month-first
        # reads 2 January, 2 March, 2 October, 3 February: it goes backwards.
        chat = "\n".join(
            f"{d}, 10:00 - Ada Example: note {i}"
            for i, d in enumerate(["01/02/2021", "03/02/2021", "10/02/2021", "02/03/2021"])
        )
        self.assertEqual(wp.parse_chat(chat, BERLIN)["date_order"], wp.DMY)
        swapped = "\n".join(
            f"{d}, 10:00 - Ada Example: note {i}"
            for i, d in enumerate(["02/01/2021", "02/03/2021", "02/10/2021", "03/02/2021"])
        )
        self.assertEqual(wp.parse_chat(swapped, BERLIN)["date_order"], wp.MDY)

    def test_an_undecidable_order_is_refused_and_the_flag_decides_it(self) -> None:
        chat = "01/02/2021, 10:00 - Ada Example: only one line"
        with self.assertRaises(wp.Refused) as caught:
            wp.parse_chat(chat, BERLIN)
        self.assertEqual(caught.exception.code, wp.EXIT_CHAT)
        self.assertIn("--date-order", str(caught.exception))
        parsed = wp.parse_chat(chat, BERLIN, wp.MDY)
        self.assertEqual(parsed["messages"][0]["date"], "2021-01-02T09:00:00Z")

    def test_dates_that_read_the_same_either_way_need_no_flag(self) -> None:
        chat = "05/05/2021, 10:00 - Ada Example: same either way"
        self.assertEqual(wp.parse_chat(chat, BERLIN)["date_order"], wp.DMY)

    def test_contradictory_dates_are_refused(self) -> None:
        chat = "13/01/2021, 10:00 - Ada Example: one\n01/14/2021, 10:00 - Bo Sample: two"
        with self.assertRaises(wp.Refused) as caught:
            wp.parse_chat(chat, BERLIN)
        self.assertEqual(caught.exception.code, wp.EXIT_CHAT)

    def test_dotted_dates_and_seconds_parse(self) -> None:
        chat = "[31.12.2020, 23:59:58] Ada Example: dotted"
        self.assertEqual(wp.parse_chat(chat, BERLIN)["messages"][0]["date"], "2020-12-31T22:59:58Z")


class TestOtherShapes(unittest.TestCase):
    def test_identical_messages_get_distinct_ids(self) -> None:
        chat = "\n".join(["[03/01/2021, 09:00:00] Ada Example: ok"] * 2)
        ids = [m["id"] for m in wp.parse_chat(chat, BERLIN, wp.DMY)["messages"]]
        self.assertEqual(len(set(ids)), 2)

    def test_text_with_no_message_line_is_refused(self) -> None:
        with self.assertRaises(wp.Refused) as caught:
            wp.parse_chat("not a chat\nat all", BERLIN)
        self.assertEqual(caught.exception.code, wp.EXIT_CHAT)

    def test_a_message_line_of_the_other_dialect_inside_a_message_is_its_text(self) -> None:
        chat = "[03/01/2021, 09:00:00] Ada Example: quoting\n31/12/2020, 21:41 - Bo Sample: hi"
        messages = wp.parse_chat(chat, BERLIN, wp.DMY)["messages"]
        self.assertEqual(len(messages), 1)
        self.assertIn("Bo Sample: hi", messages[0]["text"])


class TestTheZip(TempDir):
    def test_only_the_chat_member_is_ever_opened(self) -> None:
        zip_path = make_zip(
            self.dir,
            {
                "_chat.txt": IOS_CHAT,
                "00000001-PHOTO-2021-01-03-09-03-00.jpg": b"\xff\xd8 not really a jpeg",
                "media/clip.mp4": b"\x00\x00 not really a video",
            },
        )
        opened: list[str] = []
        real_open = zipfile.ZipFile.open

        def spy(archive, name, *a, **k):
            opened.append(name if isinstance(name, str) else name.filename)
            return real_open(archive, name, *a, **k)

        with mock.patch.object(zipfile.ZipFile, "open", spy):
            text, digest = wp.read_chat(zip_path)
        self.assertEqual(opened, ["_chat.txt"])
        self.assertEqual(text, IOS_CHAT)
        self.assertEqual(len(digest), 64)

    def test_the_android_member_name_is_found(self) -> None:
        zip_path = make_zip(self.dir, {"WhatsApp Chat with Ada Example.txt": ANDROID_CHAT, "IMG-1.jpg": b"x"})
        self.assertEqual(wp.read_chat(zip_path)[0], ANDROID_CHAT)

    def test_a_zip_with_no_chat_member_or_two_is_refused(self) -> None:
        for members in (
            {"notes.txt": "x", "IMG-1.jpg": b"x"},
            {"a/_chat.txt": IOS_CHAT, "b/_chat.txt": IOS_CHAT},
        ):
            with self.subTest(members=sorted(members)):
                zip_path = make_zip(self.dir, members)
                with self.assertRaises(wp.Refused) as caught:
                    wp.read_chat(zip_path)
                self.assertEqual(caught.exception.code, wp.EXIT_ZIP)

    def test_member_names_the_chat_when_the_name_is_unusual(self) -> None:
        zip_path = make_zip(self.dir, {"Chat-Verlauf.txt": IOS_CHAT})
        self.assertEqual(wp.read_chat(zip_path, "Chat-Verlauf.txt")[0], IOS_CHAT)

    def test_a_chat_member_over_the_cap_is_refused(self) -> None:
        zip_path = make_zip(self.dir, {"_chat.txt": IOS_CHAT})
        with mock.patch.object(wp, "CHAT_MEMBER_CAP", 10):
            with self.assertRaises(wp.Refused) as caught:
                wp.read_chat(zip_path)
        self.assertEqual(caught.exception.code, wp.EXIT_ZIP)

    def test_a_file_that_is_not_a_zip_is_refused(self) -> None:
        path = self.dir / "export.zip"
        path.write_bytes(b"plain bytes")
        with self.assertRaises(wp.Refused) as caught:
            wp.read_chat(path)
        self.assertEqual(caught.exception.code, wp.EXIT_ZIP)


class TestADamagedZipNamesNoOne(TempDir):
    """A damaged or encrypted member must not put its name in the output
    (security c83662 on #13303): on Android the name is the other person's."""

    MEMBER = "WhatsApp Chat with Ada Example.txt"

    def _zip(self) -> Path:
        path = self.dir / "export.zip"
        with zipfile.ZipFile(path, "w", zipfile.ZIP_STORED) as archive:
            archive.writestr(self.MEMBER, ANDROID_CHAT.encode("utf-8"))
            archive.writestr("IMG-1.jpg", b"x")
        os.chmod(path, 0o600)
        return path

    def _main(self, path: Path) -> tuple[int, str]:
        out, err = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            code = wp.main([str(path), "--tz", "Europe/Berlin", "--dry-run"])
        return code, out.getvalue() + err.getvalue()

    def test_a_crc_damaged_member_is_refused_without_its_name(self) -> None:
        path = self._zip()
        data = bytearray(path.read_bytes())
        at = data.index("Nearly midnight".encode("utf-8"))
        data[at] ^= 0x01  # the stored bytes no longer match the CRC
        path.write_bytes(bytes(data))
        code, output = self._main(path)
        self.assertEqual(code, wp.EXIT_ZIP)
        self.assertIn("cannot read the chat member: BadZipFile", output)
        self.assertNotIn("Ada Example", output)
        self.assertNotIn("Traceback", output)

    def test_an_encrypted_member_is_refused_without_its_name(self) -> None:
        path = self._zip()
        data = bytearray(path.read_bytes())
        name = self.MEMBER.encode("utf-8")
        # Set bit 0 (encrypted) of the member's general-purpose flags, in its
        # local header (offset 6) and its central directory entry (offset 8).
        for signature, flag_at, name_at in ((b"PK\x03\x04", 6, 30), (b"PK\x01\x02", 8, 46)):
            start = 0
            while (start := data.find(signature, start)) != -1:
                if data[start + name_at : start + name_at + len(name)] == name:
                    data[start + flag_at] |= 0x01
                start += 4
        path.write_bytes(bytes(data))
        code, output = self._main(path)
        self.assertEqual(code, wp.EXIT_ZIP)
        self.assertIn("cannot read the chat member: RuntimeError", output)
        self.assertNotIn("Ada Example", output)
        self.assertNotIn("Traceback", output)

    def test_any_other_failure_prints_its_class_name_only(self) -> None:
        path = self._zip()

        def boom(*_a, **_k):
            raise ValueError("Ada Example said something private")

        with mock.patch.object(wp, "parse_chat", boom):
            code, output = self._main(path)
        self.assertEqual(code, 1)
        self.assertEqual(output.strip(), "whatsapp_parse: failed: ValueError")


class TestTheRun(TempDir):
    NOW = datetime(2026, 12, 3, 21, 0, 0, tzinfo=timezone.utc)

    def _run(self, *extra: str) -> tuple[int, str, str]:
        zip_path = make_zip(self.dir, {"_chat.txt": IOS_CHAT, "IMG-1.jpg": b"x"})
        out, err = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            try:
                code = wp.run(args(zip_path, self.staging, *extra), now=self.NOW)
            except wp.Refused as exc:
                code = exc.code
        return code, out.getvalue(), err.getvalue()

    def test_a_run_writes_the_export_and_a_high_manifest_privately(self) -> None:
        code, out, _ = self._run()
        self.assertEqual(code, 0)
        runs = list((self.staging / "runs").iterdir())
        self.assertEqual(len(runs), 1, "no partial directory is left beside the run")
        run_dir = runs[0]
        self.assertTrue(run_dir.name.startswith("20261203T210000Z-"))
        self.assertEqual(stat.S_IMODE(run_dir.stat().st_mode), 0o700)
        for name in (wp.EXPORT_NAME, wp.MANIFEST_NAME):
            self.assertEqual(stat.S_IMODE((run_dir / name).stat().st_mode), 0o600)
        manifest = json.loads((run_dir / wp.MANIFEST_NAME).read_text("utf-8"))
        self.assertEqual(manifest["dataset_id"], "whatsapp")
        self.assertEqual(
            manifest["records"],
            [{"path": "messages.json", "mime": "application/json", "kind": "message_export", "sensitivity": "high"}],
        )
        for secret in SECRETS:
            self.assertNotIn(secret, manifest["source"])
        export = json.loads((run_dir / wp.EXPORT_NAME).read_text("utf-8"))
        self.assertEqual(export["format"], wp.EXPORT_FORMAT)
        self.assertEqual(export["tz"], "Europe/Berlin")
        self.assertEqual(len(export["messages"]), 8)
        self.assertEqual(
            set(export["messages"][1]), {"id", "date", "from", "text", "attachments", "kind", "edited"}
        )
        self.assertIn(f"run_id={run_dir.name}", out)

    def test_a_dry_run_writes_nothing_and_prints_counts_only(self) -> None:
        code, out, err = self._run("--dry-run")
        self.assertEqual(code, 0)
        self.assertFalse(self.staging.exists())
        self.assertIn("messages=8 kind_message=5 kind_system=2 kind_deleted=1", out)
        self.assertIn("senders=3", out)
        self.assertIn("first=2021-01-03T08:00:00Z", out)
        self.assertIn("last=2021-07-15T16:30:00Z", out)
        for secret in SECRETS:
            self.assertNotIn(secret, out + err)

    def test_a_real_run_prints_no_content_either(self) -> None:
        _, out, err = self._run()
        for secret in SECRETS:
            self.assertNotIn(secret, out + err)

    def test_a_bad_time_zone_is_refused_before_the_zip_is_read(self) -> None:
        zip_path = make_zip(self.dir, {"_chat.txt": IOS_CHAT})
        bad = wp.build_parser().parse_args([str(zip_path), "--tz", "Mars/Olympus", "--dry-run"])
        with mock.patch.object(wp, "read_chat") as read:
            with self.assertRaises(wp.Refused) as caught:
                wp.run(bad)
        self.assertEqual(caught.exception.code, wp.EXIT_CONFIG)
        read.assert_not_called()

    def test_a_second_run_in_the_same_second_is_refused_not_overwritten(self) -> None:
        self.assertEqual(self._run()[0], 0)
        self.assertEqual(self._run()[0], wp.EXIT_EXISTS)

    def test_an_open_zip_mode_is_warned_about(self) -> None:
        zip_path = make_zip(self.dir, {"_chat.txt": IOS_CHAT})
        os.chmod(zip_path, 0o644)
        err = io.StringIO()
        with contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(err):
            wp.run(args(zip_path, self.staging, "--dry-run"), now=self.NOW)
        self.assertIn("keep it 600", err.getvalue())

    def test_main_turns_a_refusal_into_its_exit_code(self) -> None:
        err = io.StringIO()
        with contextlib.redirect_stderr(err):
            code = wp.main([str(self.dir / "missing.zip"), "--tz", "Europe/Berlin", "--dry-run"])
        self.assertEqual(code, wp.EXIT_ZIP)
        self.assertIn("refused", err.getvalue())


if __name__ == "__main__":
    unittest.main(verbosity=2)
