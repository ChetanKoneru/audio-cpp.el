;;; audio-cpp-hold-review-test.el --- Hold-key regressions -*- lexical-binding: t; -*-

;; Copyright (C) 2026 audio-cpp.el contributors.
;; Assisted-by: Codex:GPT-6
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Hardware-free regressions for typing fallbacks and held-key ownership.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'audio-cpp)

(ert-deftest audio-cpp-hold-review-space-tap-types ()
  (with-temp-buffer
    (let ((map (make-sparse-keymap))
          (audio-cpp-mode t)
          (audio-cpp--press nil)
          (audio-cpp--typed-run nil)
          (last-command-event ?\s)
          (current-prefix-arg nil))
      (define-key map (kbd "SPC") #'self-insert-command)
      (use-local-map map)
      (cl-letf (((symbol-function 'audio-cpp--recording-p) (lambda () nil))
                ((symbol-function 'audio-cpp--hold-now) (lambda () 1.0))
                ((symbol-function 'run-at-time) (lambda (&rest _) nil)))
        (unwind-protect
            (progn
              (should (eq (audio-cpp--typing-fallback "SPC") #'self-insert-command))
              (audio-cpp--push-to-talk-typing 'dictate "SPC")
              (should (equal (buffer-string) " ")))
          (audio-cpp--hold-end))))))

(ert-deftest audio-cpp-hold-review-disable-releases-only-owned-recording ()
  (let ((audio-cpp-mode t)
        (audio-cpp-mode-map (make-sparse-keymap))
        (audio-cpp--bound-keys nil)
        (audio-cpp--typed-run nil)
        (released 0)
        audio-cpp--press)
    (cl-letf (((symbol-function 'audio-cpp--recording-p) (lambda () t)))
      (setq audio-cpp--press
            (audio-cpp--make-press :held t :on-release (lambda () (cl-incf released))))
      (audio-cpp-mode -1)
      (should (= released 1))
      (should-not audio-cpp--press)
      ;; A manually toggled recording has no held-key ownership callback.
      (setq audio-cpp-mode t
            audio-cpp--press (audio-cpp--make-press :held t))
      (audio-cpp-mode -1)
      (should (= released 1)))))

(ert-deftest audio-cpp-hold-review-typing-markers-are-released ()
  (with-temp-buffer
    (insert "x")
    (let* ((old-marker (copy-marker (point-min)))
           (audio-cpp--typed-run (list old-marker (point-min) 0.0))
           (audio-cpp--press nil))
      (audio-cpp--typing-typed (point) 0.1)
      (should-not (marker-buffer old-marker))
      (let ((new-marker (car audio-cpp--typed-run)))
        (should (marker-buffer new-marker))
        (audio-cpp--hold-end)
        (should-not (marker-buffer new-marker))
        (should-not audio-cpp--typed-run)))))

(provide 'audio-cpp-hold-review-test)
;;; audio-cpp-hold-review-test.el ends here
