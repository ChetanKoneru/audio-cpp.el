#!/usr/bin/env python3
"""Hardware-free tests for audio-cpp-mic; optionally pass a compiled helper.

The real helper is only invoked with --help or syntactically invalid options.
Capture tests compile miniaudio's null backend, which synthesizes silence and
does not enumerate or open any OS audio device.
"""

# Copyright (C) 2026 audio-cpp.el contributors.
# SPDX-License-Identifier: GPL-3.0-or-later
# Assisted-by: Codex:GPT-6

import json
import os
from pathlib import Path
import shlex
import select
import signal
import subprocess
import sys
import tempfile
import time
import unittest
import wave


ROOT = Path(__file__).resolve().parents[1]
SOURCE = ROOT / "csrc" / "audio-cpp-mic.c"
SUPPLIED_BINARY = Path(sys.argv.pop(1)).resolve() if len(sys.argv) > 1 else None


class MicrophoneHelperTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.directory = tempfile.TemporaryDirectory(prefix="audio-cpp-mic-test-")
        cls.temp = Path(cls.directory.name)
        cls.addClassCleanup(cls.directory.cleanup)
        cls.null_binary = cls.temp / "mic-null"
        cls.release_binary = SUPPLIED_BINARY or cls.temp / "mic"
        cls.compile(SOURCE, cls.null_binary, "-DAUDIO_CPP_MIC_TEST_NULL")
        if SUPPLIED_BINARY is None:
            cls.compile(SOURCE, cls.release_binary)
        # Exercise the real callback/ring/drain path with known nonzero samples.
        harness = cls.temp / "mic-frames.c"
        harness.write_text(
            '#define main audio_cpp_mic_main\n'
            f'#include "{SOURCE.as_posix()}"\n'
            '#undef main\n'
            'int main(int argc, char **argv) {\n'
            '  capture_state state; ma_device device;\n'
            '  ma_int16 samples[] = {0x1234, -2, -32768, 0, 1};\n'
            '  (void)argv; memset(&state, 0, sizeof(state));\n'
            '  memset(&device, 0, sizeof(device)); state.channels = 1;\n'
            '  if (ma_pcm_rb_init(ma_format_s16, 1, 4, NULL, NULL, &state.ring)\n'
            '      != MA_SUCCESS) return 2;\n'
            '  device.pUserData = &state;\n'
            '  data_callback(&device, NULL, samples, argc > 1 ? 5 : 3);\n'
            '  if (argc > 1) {\n'
            '    int overflow = ma_atomic_uint32_get(&state.overflow);\n'
            '    ma_pcm_rb_uninit(&state.ring); return overflow ? 0 : 3;\n'
            '  }\n'
            '  if (!drain_audio(&state, NULL, 0)) return 4;\n'
            '  ma_pcm_rb_uninit(&state.ring); return 0;\n'
            '}\n'
        )
        cls.frame_binary = cls.temp / "mic-frames"
        cls.compile(harness, cls.frame_binary)

    @classmethod
    def compile(cls, source, binary, *flags):
        command = shlex.split(os.environ.get("CC", "cc"))
        command += ["-std=c99", "-O2", "-Wno-deprecated-declarations", *flags,
                    str(source), "-o", str(binary), "-pthread", "-lm"]
        if sys.platform.startswith("linux"):
            command.append("-ldl")
        result = subprocess.run(command, stdout=subprocess.PIPE,
                                stderr=subprocess.PIPE, text=True, timeout=120)
        if result.returncode:
            raise RuntimeError(f"Compilation failed: {command!r}\n{result.stderr}")

    def run_helper(self, *args, real=False):
        binary = self.release_binary if real else self.null_binary
        return subprocess.run([str(binary), *args], stdout=subprocess.PIPE,
                              stderr=subprocess.PIPE, timeout=10)

    def test_help_does_not_capture(self):
        result = self.run_helper("--help", real=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn(b"Usage:", result.stdout)
        self.assertEqual(result.stderr, b"")

    def test_invalid_options_are_rejected_without_capture(self):
        invalid = [
            ["--unknown"], ["--device"], ["--device", "-1"],
            ["--device", "0abc"], ["--device", "4294967296"],
            ["--device", "0", "--device-name", "anything"],
            ["--rate", "0"], ["--rate", "999999999999999999999999"],
            ["--channels", "0"], ["--channels", "33"],
            ["--buffer-seconds", "0"], ["--buffer-seconds", "61"],
            ["--timeout", "nan"], ["--timeout", "inf"],
            ["--timeout", "-1"], ["--timeout", "0"],
            ["--list", "--output", "unused.wav"],
        ]
        for args in invalid:
            with self.subTest(args=args):
                result = self.run_helper(*args, real=True)
                self.assertEqual(result.returncode, 2, result.stderr)
                self.assertEqual(result.stdout, b"")
                self.assertNotIn(b"Capturing", result.stderr)

    def test_list_is_machine_readable(self):
        result = self.run_helper("--list")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(json.loads(result.stdout), [
            {"index": 0, "name": "NULL Capture Device", "default": True}
        ])

    def test_unknown_device_is_not_replaced_by_default(self):
        for args in [["--device", "99"], ["--device-name", "not present"]]:
            with self.subTest(args=args):
                result = self.run_helper(*args)
                self.assertEqual(result.returncode, 1)
                self.assertEqual(result.stdout, b"")
                self.assertNotIn(b"Capturing", result.stderr)

    def test_raw_capture_timeout_and_device_index(self):
        result = self.run_helper("--device", "0", "--timeout", "0.12",
                                 "--rate", "8000", "--channels", "2")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertGreater(len(result.stdout), 0)
        self.assertEqual(len(result.stdout) % 4, 0)
        self.assertEqual(set(result.stdout), {0})

    def test_wav_capture_timeout_and_device_name(self):
        path = self.temp / "timeout.wav"
        result = self.run_helper("--device-name", "NULL Capture Device",
                                 "--timeout", "0.12", "--output", str(path))
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout, b"")
        self.check_wav(path)
        self.assertEqual(path.stat().st_mode & 0o777, 0o600)

    def test_wav_output_rejects_symlinks(self):
        target = self.temp / "keep.txt"
        target.write_text("untouched")
        link = self.temp / "output-link.wav"
        link.symlink_to(target)
        result = self.run_helper("--output", str(link), "--timeout", "0.01")
        self.assertEqual(result.returncode, 1)
        self.assertEqual(target.read_text(), "untouched")
        self.assertNotIn(b"Capturing", result.stderr)

    def check_wav(self, path):
        with wave.open(str(path), "rb") as recording:
            self.assertEqual(recording.getnchannels(), 1)
            self.assertEqual(recording.getsampwidth(), 2)
            self.assertEqual(recording.getframerate(), 16000)
            self.assertGreater(recording.getnframes(), 0)
            self.assertEqual(set(recording.readframes(recording.getnframes())), {0})

    def start_capture(self, *args):
        process = subprocess.Popen([str(self.null_binary), *args],
                                   stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        self.addCleanup(self.stop_process, process)
        # Readiness is emitted after the device has started, not before init.
        self.assertTrue(select.select([process.stderr], [], [], 5)[0],
                        "Capture helper did not become ready")
        ready = process.stderr.readline()
        self.assertIn(b"Capturing audio", ready)
        time.sleep(0.08)
        return process

    @staticmethod
    def stop_process(process):
        if process.poll() is None:
            process.kill()
        process.communicate(timeout=5)

    def test_sigint_finalizes_wav(self):
        path = self.temp / "signal.wav"
        process = self.start_capture("--output", str(path))
        process.send_signal(signal.SIGINT)
        stdout, stderr = process.communicate(timeout=5)
        self.assertEqual(process.returncode, 0, stderr)
        self.assertEqual(stdout, b"")
        self.check_wav(path)

    def test_sigterm_stops_raw_capture(self):
        process = self.start_capture()
        process.send_signal(signal.SIGTERM)
        stdout, stderr = process.communicate(timeout=5)
        self.assertEqual(process.returncode, 0, stderr)
        self.assertGreater(len(stdout), 0)
        self.assertEqual(len(stdout) % 2, 0)

    def test_sigint_drains_after_stdout_backpressure(self):
        # Fill even a 64 KiB OS pipe, then leave capture blocked longer than
        # the former one-second ring. Reading resumes only after the signal.
        process = self.start_capture("--rate", "48000", "--channels", "2")
        time.sleep(1.3)
        process.send_signal(signal.SIGINT)
        stdout, stderr = process.communicate(timeout=5)
        self.assertEqual(process.returncode, 0, stderr)
        self.assertGreater(len(stdout), 192000)
        self.assertEqual(len(stdout) % 4, 0)

    def test_broken_pipe_reports_error(self):
        process = self.start_capture()
        process.stdout.close()
        process.stdout = None
        _, stderr = process.communicate(timeout=5)
        self.assertEqual(process.returncode, 1, stderr)
        self.assertIn(b"Failed to write captured audio", stderr)

    def test_callback_raw_data_is_little_endian(self):
        result = subprocess.run([str(self.frame_binary)], stdout=subprocess.PIPE,
                                stderr=subprocess.PIPE, timeout=5)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout, b"\x34\x12\xfe\xff\x00\x80")

    def test_callback_overflow_fails_explicitly(self):
        result = subprocess.run([str(self.frame_binary), "overflow"],
                                stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                timeout=5)
        self.assertEqual(result.returncode, 0, result.stderr)


if __name__ == "__main__":
    unittest.main(verbosity=2)
