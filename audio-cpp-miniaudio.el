;;; audio-cpp-miniaudio.el --- Optional native microphone capture -*- lexical-binding: t; -*-

;; Copyright (C) 2026 audio-cpp.el contributors.
;; Author: Chetan Koneru <hadoopchetan@gmail.com>
;; Assisted-by: Codex:GPT-6
;; URL: https://github.com/ChetanKoneru/audio-cpp.el

;; This program is free software; you can redistribute it and/or modify
;; it under the terms of the GNU General Public License as published by
;; the Free Software Foundation, either version 3 of the License, or (at
;; your option) any later version.

;;; Commentary:
;; Optional macOS/Linux microphone backend for audio-cpp.  The bundled C
;; helper lists microphones, writes WAV recordings, or streams raw PCM.
;; `audio-cpp-build-helper' compiles it without accessing audio hardware.
;; Loading this library performs neither compilation nor microphone access.

;;; Code:

(require 'cl-lib)
(require 'json)
(require 'subr-x)

(defgroup audio-cpp-miniaudio nil
  "Native microphone capture for audio-cpp."
  :group 'audio-cpp)

(defcustom audio-cpp-recording-backend 'ffmpeg
  "Microphone capture backend.
Miniaudio supports macOS and Linux and builds a small native helper.
FFmpeg is still used to convert existing media files."
  :type '(choice (const ffmpeg) (const miniaudio))
  :group 'audio-cpp-miniaudio)

(defcustom audio-cpp-miniaudio-device nil
  "Miniaudio capture device name or current enumeration index.
Nil selects the operating system's default microphone at capture start.
Choose \"System default\" in `audio-cpp-select-input-device' to restore this.
Select a name to keep using a specific microphone regardless of OS settings;
indexes can change when devices are added or removed.  Set this with
`audio-cpp-select-input-device' after selecting the miniaudio backend."
  :type '(choice (const :tag "System default" nil) string natnum)
  :group 'audio-cpp-miniaudio)

(defcustom audio-cpp-miniaudio-program nil
  "Prebuilt helper program, or nil to use the automatically built helper."
  :type '(choice (const :tag "Build bundled helper" nil) string)
  :risky t
  :group 'audio-cpp-miniaudio)

(defcustom audio-cpp-miniaudio-auto-build t
  "Whether first miniaudio use builds a missing or outdated helper.
For installation-time builds, call `audio-cpp-build-helper' from your
package configuration.  Neither option opens a microphone while building."
  :type 'boolean
  :group 'audio-cpp-miniaudio)

(defcustom audio-cpp-miniaudio-build-directory
  (locate-user-emacs-file "audio-cpp/native/")
  "Writable directory for the locally compiled helper.
The package installation directory is never modified."
  :type 'directory
  :risky t
  :group 'audio-cpp-miniaudio)

(defcustom audio-cpp-miniaudio-compiler "cc"
  "C compiler used to build the miniaudio helper."
  :type 'string
  :risky t
  :group 'audio-cpp-miniaudio)

(defconst audio-cpp--miniaudio-source-directory
  (file-name-directory (or load-file-name buffer-file-name
                           (locate-library "audio-cpp-miniaudio")
                           (expand-file-name "audio-cpp-miniaudio.el" default-directory)))
  "Directory containing this library and the bundled C sources.")

(defun audio-cpp--miniaudio-sources ()
  "Return the native helper source and pinned header paths."
  (mapcar (lambda (name)
            (expand-file-name name audio-cpp--miniaudio-source-directory))
          '("csrc/audio-cpp-mic.c" "csrc/miniaudio.h")))

(defun audio-cpp--miniaudio-binary ()
  "Return the locally built helper's absolute path."
  (expand-file-name (concat "audio-cpp-mic-" system-configuration)
                    audio-cpp-miniaudio-build-directory))

(defun audio-cpp--miniaudio-build-flags ()
  "Return platform-specific compiler and linker flags for the helper."
  (append '("-std=c99" "-O2" "-pthread" "-lm")
          (when (eq system-type 'gnu/linux) '("-ldl"))))

(defun audio-cpp--miniaudio-fingerprint ()
  "Return a hash of the native sources and build configuration."
  (let ((print-length nil) (print-level nil))
    (secure-hash
     'sha256
     (prin1-to-string
      (list system-configuration audio-cpp-miniaudio-compiler
            (audio-cpp--miniaudio-build-flags)
            (mapcar (lambda (file)
                      (with-temp-buffer
			(set-buffer-multibyte nil)
			(insert-file-contents-literally file)
			(secure-hash 'sha256 (current-buffer))))
                    (audio-cpp--miniaudio-sources)))))))

(defun audio-cpp--miniaudio-current-p ()
  "Return non-nil if the local helper is executable and current."
  (let* ((binary (audio-cpp--miniaudio-binary))
         (stamp (concat binary ".sha256")))
    (and (file-executable-p binary)
         (file-readable-p stamp)
         (cl-every #'file-readable-p (audio-cpp--miniaudio-sources))
         (equal (with-temp-buffer
                  (insert-file-contents stamp) (buffer-string))
                (audio-cpp--miniaudio-fingerprint)))))

;;;###autoload
(defun audio-cpp-build-helper (&optional force)
  "Build the optional miniaudio helper and return its filename.
Reuse a current build unless FORCE is non-nil (interactively, a prefix).
Requires a C compiler on macOS or Linux.  Build diagnostics are written
to `*audio-cpp-build*'.  No audio devices are opened."
  (interactive "P")
  (unless (memq system-type '(darwin gnu/linux))
    (user-error "Automatic miniaudio builds support macOS and Linux"))
  (unless (and (not force) (audio-cpp--miniaudio-current-p))
    (unless (executable-find audio-cpp-miniaudio-compiler)
      (user-error "Install a C compiler or set `audio-cpp-miniaudio-program'"))
    (let* ((sources (audio-cpp--miniaudio-sources))
           (binary (audio-cpp--miniaudio-binary))
           (log (get-buffer-create "*audio-cpp-build*")))
      (dolist (source sources)
        (unless (file-readable-p source)
          (user-error "Missing miniaudio source: %s; reinstall with csrc/" source)))
      (make-directory (file-name-directory binary) t)
      (let ((output (make-temp-file (concat binary "-build-")))
            (fingerprint (audio-cpp--miniaudio-fingerprint))
            (default-directory audio-cpp--miniaudio-source-directory))
        (unwind-protect
            (progn
              (with-current-buffer log (erase-buffer))
              (message "audio-cpp: building miniaudio microphone helper")
              (unless (eq 0 (apply #'call-process audio-cpp-miniaudio-compiler
                                   nil (list log t) nil
                                   (append (list (car sources) "-o" output)
                                           (audio-cpp--miniaudio-build-flags))))
                (user-error "Miniaudio build failed; see *audio-cpp-build*"))
              (set-file-modes output #o700)
              (rename-file output binary t)
              (with-temp-file (concat binary ".sha256") (insert fingerprint))
              (message "audio-cpp: miniaudio helper ready"))
          (when (file-exists-p output)
            (delete-file output))))))
  (audio-cpp--miniaudio-binary))

(defvar audio-cpp--miniaudio-build-process nil
  "Compiler process for a first-use background build.")

(defun audio-cpp--miniaudio-build-async ()
  "Start a native helper build without blocking or opening audio hardware."
  (unless (process-live-p audio-cpp--miniaudio-build-process)
    (unless (memq system-type '(darwin gnu/linux))
      (user-error "Automatic miniaudio builds support macOS and Linux"))
    (unless (executable-find audio-cpp-miniaudio-compiler)
      (user-error "Install a C compiler or set `audio-cpp-miniaudio-program'"))
    (let* ((sources (audio-cpp--miniaudio-sources))
           (binary (audio-cpp--miniaudio-binary))
           (fingerprint (audio-cpp--miniaudio-fingerprint))
           (log (get-buffer-create "*audio-cpp-build*"))
           (default-directory audio-cpp--miniaudio-source-directory)
           output)
      (make-directory (file-name-directory binary) t)
      (setq output (make-temp-file (concat binary "-build-")))
      (with-current-buffer log (erase-buffer))
      (condition-case err
          (setq audio-cpp--miniaudio-build-process
                (make-process
                 :name "audio-cpp-build" :buffer log :stderr log :noquery t
                 :connection-type 'pipe
                 :command (append (list audio-cpp-miniaudio-compiler
                                        (car sources) "-o" output)
                                  (audio-cpp--miniaudio-build-flags))
                 :sentinel
                 (lambda (process _event)
                   (when (memq (process-status process) '(exit signal failed closed))
                     (unwind-protect
                         (condition-case error-data
                             (if (and (eq (process-status process) 'exit)
                                      (zerop (process-exit-status process)))
                                 (progn
                                   (set-file-modes output #o700)
                                   (rename-file output binary t)
                                   (with-temp-file (concat binary ".sha256")
                                     (insert fingerprint))
                                   (message "audio-cpp: helper ready; invoke dictation again"))
                               (display-warning 'audio-cpp
                                                "Helper build failed; see *audio-cpp-build*"))
                           (error (display-warning 'audio-cpp
                                                   (error-message-string error-data))))
                       (when (file-exists-p output) (delete-file output))
                       (when (eq process audio-cpp--miniaudio-build-process)
                         (setq audio-cpp--miniaudio-build-process nil)))))))
        ((error quit)
         (when (file-exists-p output) (delete-file output))
         (signal (car err) (cdr err)))))))

(defun audio-cpp--miniaudio-program ()
  "Return an executable native helper, building it when enabled."
  (if audio-cpp-miniaudio-program
      (or (executable-find audio-cpp-miniaudio-program)
          (user-error "Cannot execute miniaudio helper: %s"
                      audio-cpp-miniaudio-program))
    (cond
     ((audio-cpp--miniaudio-current-p) (audio-cpp--miniaudio-binary))
     (audio-cpp-miniaudio-auto-build
      (audio-cpp--miniaudio-build-async)
      (user-error "Building miniaudio in background; retry when *audio-cpp-build* finishes"))
     (t (user-error "Run `audio-cpp-build-helper' before using miniaudio")))))

(defun audio-cpp--miniaudio-command (rate channels timeout &optional output)
  "Return native capture command for RATE, CHANNELS, TIMEOUT and OUTPUT.
Nil OUTPUT selects raw PCM stdout; otherwise write a WAV file there."
  (append
   (list (audio-cpp--miniaudio-program)
         "--rate" (number-to-string rate)
         "--channels" (number-to-string channels))
   (cond
    ((null audio-cpp-miniaudio-device) nil)
    ((natnump audio-cpp-miniaudio-device)
     (list "--device" (number-to-string audio-cpp-miniaudio-device)))
    ((stringp audio-cpp-miniaudio-device)
     (list "--device-name" audio-cpp-miniaudio-device))
    (t (user-error "Invalid miniaudio device: %S" audio-cpp-miniaudio-device)))
   (when timeout (list "--timeout" (number-to-string timeout)))
   (when output (list "--output" output))))

(defun audio-cpp--miniaudio-devices ()
  "Return miniaudio (LABEL . NAME) capture devices from the helper."
  (let* ((program (audio-cpp--miniaudio-program))
         (errors (make-temp-file "audio-cpp-devices-"))
         (output
          (unwind-protect
              (with-temp-buffer
                ;; Backends may log diagnostics on stderr even on success.
                ;; Keep those messages outside the machine-readable JSON.
                (unless (eq 0 (call-process program nil (list t errors) nil "--list"))
                  (let ((stdout (buffer-string)))
                    (erase-buffer)
                    (insert-file-contents errors)
                    (user-error "Cannot list miniaudio devices: %s"
                                (string-trim (concat stdout "\n" (buffer-string))))))
                (buffer-string))
            (delete-file errors)))
         (json-array-type 'list)
         (json-object-type 'alist)
         (json-key-type 'symbol)
         (json-false nil)
         (devices (json-read-from-string output)))
    (mapcar (lambda (device)
              (let ((name (alist-get 'name device)))
                (unless (stringp name)
                  (user-error "Invalid device list from miniaudio helper"))
                (cons (format "[%s] %s%s" (alist-get 'index device) name
                              (if (alist-get 'default device) " (default)" ""))
                      (if (> (cl-count name devices
                                       :key (lambda (item) (alist-get 'name item))
                                       :test #'equal) 1)
                          (alist-get 'index device)
                        name))))
            devices)))

(provide 'audio-cpp-miniaudio)
;;; audio-cpp-miniaudio.el ends here
