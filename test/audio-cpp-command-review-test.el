;;; audio-cpp-command-review-test.el --- Voice command regressions -*- lexical-binding: t; -*-

;; Copyright (C) 2026 audio-cpp.el contributors.
;; Assisted-by: Codex:GPT-6
;; This program is free software; you can redistribute it and/or modify
;; it under the terms of the GNU General Public License as published by
;; the Free Software Foundation, either version 3 of the License, or (at
;; your option) any later version.

;;; Commentary:
;; Offline regressions for match data, dictation ownership and navigation.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'org)
(require 'audio-cpp)

(ert-deftest audio-cpp-review-count-range-preserves-match-data ()
  (with-temp-buffer
    (insert (mapconcat (lambda (n) (format "word%d" n))
                       (number-sequence 1 30) " "))
    (let ((range (audio-cpp--structural-range "last twenty three words")))
      (should (equal (buffer-substring-no-properties (nth 0 range) (nth 1 range))
                     (mapconcat (lambda (n) (format "word%d" n))
                                (number-sequence 8 30) " "))))))

(ert-deftest audio-cpp-review-scoped-replace-preserves-match-data ()
  (with-temp-buffer
    (insert "red blue\nred blue")
    (goto-char (point-min))
    (audio-cpp-cmd-replace "red with green in this line")
    (should (equal (buffer-string) "green blue\nred blue"))))

(ert-deftest audio-cpp-review-command-only-returns-position ()
  (with-temp-buffer
    (insert "existing")
    (goto-char (point-min))
    (let ((audio-cpp--last-dictation nil))
      (should (integerp (audio-cpp-insert-dictation "okay go to bottom")))
      (should (= (point) (point-max))))))

(ert-deftest audio-cpp-review-command-only-cursor-end-delivery ()
  (with-temp-buffer
    (insert "existing")
    (goto-char (point-min))
    (let ((audio-cpp--marker (point-marker))
          (audio-cpp--point-buffer (current-buffer))
          (audio-cpp-return-cursor 'end)
          (audio-cpp-insert-text-at-point t)
          (audio-cpp-after-insert-hook nil))
      (audio-cpp--insert-dictation-result "okay go to bottom")
      (should (= (point) (point-max))))))

(ert-deftest audio-cpp-review-scratch-does-not-include-command-movement ()
  (with-temp-buffer
    (insert "KEEP THIS EXISTING TEXT")
    (goto-char (point-min))
    (let ((audio-cpp--last-dictation nil))
      (audio-cpp-insert-dictation "hello okay go to bottom")
      (audio-cpp-cmd-scratch)
      (should (equal (buffer-string) "KEEP THIS EXISTING TEXT")))))

(ert-deftest audio-cpp-review-scratch-tracks-insertion-after-structural-movement ()
  (with-temp-buffer
    (insert "KEEP THIS EXISTING TEXT")
    (goto-char (point-min))
    (let ((audio-cpp--last-dictation nil))
      (cl-letf (((symbol-function 'audio-cpp--insert-structured)
                 (lambda (text) (goto-char (point-max)) (insert text))))
        (audio-cpp-insert-dictation "spoken"))
      (audio-cpp-cmd-scratch)
      (should (equal (buffer-string) "KEEP THIS EXISTING TEXT")))))

(ert-deftest audio-cpp-review-scratch-keeps-unrecognized-wake-text-together ()
  (with-temp-buffer
    (let ((audio-cpp--last-dictation nil))
      (audio-cpp-insert-dictation "we are okay with that")
      (audio-cpp-cmd-scratch)
      (should (equal (buffer-string) "")))))

(ert-deftest audio-cpp-review-dictation-releases-replaced-markers ()
  (with-temp-buffer
    (let ((audio-cpp--last-dictation nil))
      (audio-cpp-insert-dictation "first")
      (let ((old audio-cpp--last-dictation))
        (audio-cpp-insert-dictation "second")
        (should-not (marker-buffer (car old)))
        (should-not (marker-buffer (cdr old)))))))

(ert-deftest audio-cpp-review-wake-punctuation-is-stripped ()
  (let ((audio-cpp-wake-words '("okay")))
    (should (equal (audio-cpp--strip-wake "Okay, select that") "select that"))
    (should (equal (audio-cpp--strip-wake "okay!? go back") "go back"))
    (should-not (audio-cpp--strip-wake "okayness go back"))))

(ert-deftest audio-cpp-review-join-count-means-total-sentences ()
  (dolist (case '(("two" nil "One. Two Three.")
                  (nil nil "One. Two Three.")
                  ("three" nil "One Two Three.")
                  ("two" t "One. Two, Three.")
                  ("one" nil "One. Two. Three.")))
    (with-temp-buffer
      (insert "One. Two. Three.")
      (audio-cpp-cmd-join (nth 0 case) (nth 1 case))
      (should (equal (buffer-string) (nth 2 case))))))

(ert-deftest audio-cpp-review-schedule-preserves-full-date-input ()
  (dolist (input '("march 5" "+1" "on tuesday"))
    (let (parsed)
      (cl-letf (((symbol-function 'org-read-date)
                 (lambda (_with-time _to-time from &rest _)
                   (setq parsed from) (encode-time 0 0 12 5 3 2027)))
                ((symbol-function 'org-schedule) (lambda (&rest _) nil)))
        (audio-cpp-cmd-schedule input)
        (should (equal parsed (string-remove-prefix "on " input)))))))

(ert-deftest audio-cpp-review-go-back-switches-buffers-and-releases-marker ()
  (save-window-excursion
    (let ((origin (generate-new-buffer " *audio-cpp-go-origin*"))
          (other (generate-new-buffer " *audio-cpp-go-other*"))
          (audio-cpp--go-from nil))
      (unwind-protect
          (progn
            (with-current-buffer origin
              (insert "one two")
              (goto-char (point-min))
              (audio-cpp-cmd-go "after" "two"))
            (let ((old audio-cpp--go-from))
              (switch-to-buffer other)
              (insert "another buffer")
              (audio-cpp-cmd-go-back)
              (should (eq (current-buffer) origin))
              (should (= (point) (point-min)))
              (should-not (marker-buffer old))
              (audio-cpp-cmd-go-back)
              (should (eq (current-buffer) other))))
        (when (markerp audio-cpp--go-from) (set-marker audio-cpp--go-from nil))
        (kill-buffer origin)
        (kill-buffer other)))))

(ert-deftest audio-cpp-review-go-heading-flattens-nested-index ()
  (with-temp-buffer
    (insert "Parent\nChild\nGrandchild\n")
    (let ((case-fold-search nil)
          (imenu-create-index-function
           (lambda () '(("Parent" ("Child" ("Grandchild" . 14)))))))
      (audio-cpp-cmd-go-heading "grandchild")
      (should (= (point) 14)))))

(ert-deftest audio-cpp-review-replace-tries-longest-source-first ()
  (should (equal (audio-cpp--replace-splits "tea with milk with coffee")
                 '(("tea with milk" . "coffee")
                   ("tea" . "milk with coffee")))))

(provide 'audio-cpp-command-review-test)
;;; audio-cpp-command-review-test.el ends here
