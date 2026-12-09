;;; audio-cpp-miniaudio-test.el --- Native capture tests -*- lexical-binding: t; -*-

;; Copyright (C) 2026 audio-cpp.el contributors.
;; Assisted-by: Codex:GPT-6
;; This program is free software; you can redistribute it and/or modify
;; it under the terms of the GNU General Public License as published by
;; the Free Software Foundation, either version 3 of the License, or (at
;; your option) any later version.

;;; Commentary:
;; Offline tests: no compiler, microphone, or server is required by ERT.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'audio-cpp)

(ert-deftest audio-cpp-miniaudio-record-and-live-commands ()
  (let ((audio-cpp-recording-backend 'miniaudio)
        (audio-cpp-miniaudio-device "USB Microphone")
        (audio-cpp--input-file nil)
        (audio-cpp-sample-rate 16000)
        (audio-cpp-channels 1)
        (audio-cpp-recording-timeout 5))
    (cl-letf (((symbol-function 'audio-cpp--miniaudio-program)
               (lambda () "/mock/audio-cpp-mic")))
      (should (equal (audio-cpp--record-command "/tmp/capture.wav")
                     '("/mock/audio-cpp-mic" "--rate" "16000" "--channels" "1"
                       "--device-name" "USB Microphone" "--timeout" "5"
                       "--output" "/tmp/capture.wav")))
      (should-not (member "--output" (audio-cpp--live-capture-command))))))

(ert-deftest audio-cpp-miniaudio-default-and-index-devices ()
  (let ((audio-cpp-miniaudio-device nil))
    (cl-letf (((symbol-function 'audio-cpp--miniaudio-program)
               (lambda () "mic")))
      (should (equal (audio-cpp--miniaudio-command 16000 1 nil)
                     '("mic" "--rate" "16000" "--channels" "1")))
      (setq audio-cpp-miniaudio-device 0)
      (should (member "--device" (audio-cpp--miniaudio-command 16000 1 nil)))
      (should-not (member "--device-name"
                          (audio-cpp--miniaudio-command 16000 1 nil))))))

(ert-deftest audio-cpp-miniaudio-media-still-converts-with-ffmpeg ()
  (let ((audio-cpp-recording-backend 'miniaudio)
        (audio-cpp--input-file "/tmp/media.mp3"))
    (cl-letf (((symbol-function 'audio-cpp--ffmpeg-record-command)
               (lambda (output) (list "ffmpeg" output))))
      (should (equal (audio-cpp--record-command "/tmp/output.wav")
                     '("ffmpeg" "/tmp/output.wav"))))))

(ert-deftest audio-cpp-miniaudio-auto-build-on-first-use ()
  (let ((audio-cpp-miniaudio-program nil)
        (audio-cpp-miniaudio-auto-build t)
        built)
    (cl-letf (((symbol-function 'audio-cpp--miniaudio-current-p) (lambda () nil))
              ((symbol-function 'audio-cpp--miniaudio-build-async)
               (lambda () (setq built t))))
      (should-error (audio-cpp--miniaudio-program) :type 'user-error)
      (should built)
      (setq audio-cpp-miniaudio-auto-build nil
            built nil)
      (should-error (audio-cpp--miniaudio-program) :type 'user-error)
      (should-not built))))

(ert-deftest audio-cpp-miniaudio-list-and-select-device ()
  (let ((audio-cpp-recording-backend 'miniaudio)
        (audio-cpp-miniaudio-device nil)
        (audio-cpp-input-device ":Old FFmpeg Device"))
    (cl-letf (((symbol-function 'audio-cpp--miniaudio-program) (lambda () "mic"))
              ((symbol-function 'call-process)
               (lambda (_program _input output _display &rest arguments)
                 (should (equal arguments '("--list")))
                 (with-temp-file (cadr output) (insert "Backend diagnostic\n"))
                 (insert "[{\"index\":0,\"name\":\"USB Microphone\",\"default\":true}]")
                 0)))
      (should (equal (audio-cpp--list-input-devices)
                     '(("System default" . nil)
                       ("[0] USB Microphone (default)" . "USB Microphone"))))
      (audio-cpp-select-input-device "USB Microphone")
      (should (equal audio-cpp-miniaudio-device "USB Microphone"))
      (should (equal audio-cpp-input-device ":Old FFmpeg Device"))
      (cl-letf (((symbol-function 'completing-read)
                 (lambda (_prompt _collection _predicate _require-match
				  _initial _history default &rest _)
                   (should (equal default "System default"))
                   default)))
        (call-interactively #'audio-cpp-select-input-device))
      (should-not audio-cpp-miniaudio-device)
      (should-not (member "--device-name" (audio-cpp--miniaudio-command 16000 1 nil)))
      (should-not (member "--device" (audio-cpp--miniaudio-command 16000 1 nil)))
      (should-error (audio-cpp-select-input-device "absent") :type 'user-error))))

(ert-deftest audio-cpp-miniaudio-device-errors-include-stderr ()
  (cl-letf (((symbol-function 'audio-cpp--miniaudio-program) (lambda () "mic"))
            ((symbol-function 'call-process)
             (lambda (_program _input output &rest _)
               (with-temp-file (cadr output) (insert "Audio context failed"))
               1)))
    (let ((error (should-error (audio-cpp--miniaudio-devices) :type 'user-error)))
      (should (string-match-p "Audio context failed" (error-message-string error))))))

(ert-deftest audio-cpp-miniaudio-native-stop-waits-for-helper ()
  (let ((audio-cpp--live-input-process 'mic)
        (audio-cpp--live-process 'curl)
        (audio-cpp-live-inline nil)
        interrupted eof)
    (cl-letf (((symbol-function 'process-live-p) (lambda (_) t))
              ((symbol-function 'process-get)
               (lambda (_process key)
                 (when (eq key 'audio-cpp-capture-backend) 'miniaudio)))
              ((symbol-function 'process-put) (lambda (&rest _) nil))
              ((symbol-function 'interrupt-process)
               (lambda (process &rest _) (setq interrupted process)))
              ((symbol-function 'process-send-eof)
               (lambda (&rest _) (setq eof t))))
      (audio-cpp--stop-live)
      (should (eq interrupted 'mic))
      (should-not eof))))

(ert-deftest audio-cpp-miniaudio-duplicate-names-use-index ()
  (cl-letf (((symbol-function 'audio-cpp--miniaudio-program) (lambda () "mic"))
            ((symbol-function 'call-process)
             (lambda (&rest _)
               (insert "[{\"index\":0,\"name\":\"USB Mic\"},"
                       "{\"index\":1,\"name\":\"USB Mic\"}]")
               0)))
    (should (equal (audio-cpp--miniaudio-devices)
                   '(("[0] USB Mic" . 0) ("[1] USB Mic" . 1))))))

(ert-deftest audio-cpp-miniaudio-cache-detects-changed-source-with-old-timestamp ()
  (let* ((print-length 1)
         (print-level 1)
         (directory (make-temp-file "audio-cpp-build-cache-" t))
         (audio-cpp-miniaudio-build-directory directory)
         (source (expand-file-name "source.c" directory)))
    (unwind-protect
        (progn
          (with-temp-file source (insert "source version one"))
          (cl-letf (((symbol-function 'executable-find) (lambda (_) "/mock/cc"))
                    ((symbol-function 'audio-cpp--miniaudio-sources)
                     (lambda () (list source)))
                    ((symbol-function 'call-process)
                     (lambda (_compiler _input _output _display &rest args)
                       (with-temp-file (cadr (member "-o" args)) (insert "binary"))
                       0)))
            (audio-cpp-build-helper t)
            (should (audio-cpp--miniaudio-current-p))
            (with-temp-file source (insert "source version two"))
            (set-file-times source (seconds-to-time 1))
            (should-not (audio-cpp--miniaudio-current-p))))
      (delete-directory directory t))))

(ert-deftest audio-cpp-miniaudio-failed-build-preserves-binary ()
  (let* ((directory (make-temp-file "audio-cpp-build-test-" t))
         (audio-cpp-miniaudio-build-directory directory)
         (audio-cpp-miniaudio-compiler "cc")
         (binary (audio-cpp--miniaudio-binary)))
    (unwind-protect
        (progn
          (with-temp-file binary (insert "old executable"))
          (cl-letf (((symbol-function 'executable-find) (lambda (_) "/mock/cc"))
                    ((symbol-function 'audio-cpp--miniaudio-sources)
                     (lambda () (list binary binary)))
                    ((symbol-function 'call-process) (lambda (&rest _) 1)))
            (should-error (audio-cpp-build-helper t) :type 'user-error)
            (should (equal (with-temp-buffer
                             (insert-file-contents binary) (buffer-string))
                           "old executable"))
            (should (equal (directory-files directory nil "^[^.]")
                           (list (file-name-nondirectory binary))))))
      (delete-directory directory t))))

(ert-deftest audio-cpp-miniaudio-quit-during-record-build-cleans-session ()
  (with-temp-buffer
    (let ((audio-cpp--point-buffer (current-buffer))
          (audio-cpp--marker (point-marker))
          (audio-cpp--input-file nil)
          (audio-cpp-temp-file nil)
          (audio-cpp--session-temp-file nil)
          (audio-cpp--session-temp-owned nil)
          path quit-seen)
      (cl-letf (((symbol-function 'audio-cpp--record-command)
                 (lambda (output) (setq path output) (signal 'quit nil))))
        (condition-case nil
            (audio-cpp--record-audio)
          (quit (setq quit-seen t)))
        (unwind-protect
            (progn
              (should quit-seen)
              (should-not (file-exists-p path))
              (should-not audio-cpp--point-buffer)
              (should-not audio-cpp--session-temp-file))
          (when (file-exists-p path) (delete-file path)))))))

(ert-deftest audio-cpp-miniaudio-quit-during-live-build-cleans-session ()
  (with-temp-buffer
    (let ((audio-cpp-server-mode 'remote)
          (audio-cpp-model "test-model")
          (audio-cpp--point-buffer nil)
          (audio-cpp--marker (make-marker))
          (audio-cpp--live-process nil)
          (audio-cpp--live-input-process nil)
          (audio-cpp--recording-process nil)
          (audio-cpp--transcribing-process nil)
          (audio-cpp-before-transcription-hook nil)
          quit-seen)
      (cl-letf (((symbol-function 'audio-cpp--server-executable-p) (lambda (_) t))
                ((symbol-function 'audio-cpp--live-capture-command)
                 (lambda () (signal 'quit nil))))
        (condition-case nil
            (audio-cpp--start-live)
          (quit (setq quit-seen t)))
        (should quit-seen)
        (should-not audio-cpp--point-buffer)
        (should-not (marker-buffer audio-cpp--marker))))))

(provide 'audio-cpp-miniaudio-test)
;;; audio-cpp-miniaudio-test.el ends here
