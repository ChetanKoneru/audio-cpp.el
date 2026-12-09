;;; audio-cpp-correction-review-test.el --- Correction regressions -*- lexical-binding: t; -*-

;; Copyright (C) 2026 audio-cpp.el contributors.
;; Assisted-by: Codex:GPT-6
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Regression tests for correction boundaries, cardinal numbers and formatting.

;;; Code:

(require 'ert)
(require 'org)
(require 'audio-cpp-commands)

(ert-deftest audio-cpp-review-corrections-punctuation-and-case-folding ()
  (let ((audio-cpp-format-dictation t)
        (audio-cpp-corrections-learned nil)
        (audio-cpp-corrections '(("teh." . "the.")))
        (case-fold-search nil))
    (should (equal (audio-cpp-apply-corrections "Teh. teh. TEH. teh.x")
                   "The. the. THE. teh.x"))))

(ert-deftest audio-cpp-review-correct-everywhere-preserves-match-case ()
  (with-temp-buffer
    (let ((audio-cpp-corrections-learned nil)
          (audio-cpp-corrections-autosave nil)
          (case-fold-search nil))
      (insert "Teh teh TEH tehran")
      (audio-cpp-correct 1 4 "the" t)
      (should (equal (buffer-string) "the the THE tehran")))))

(ert-deftest audio-cpp-review-correct-everywhere-does-not-replace-correction ()
  (with-temp-buffer
    (let ((audio-cpp-corrections-learned nil)
          (audio-cpp-corrections-autosave nil))
      (insert "new york and new york")
      (audio-cpp-correct 1 9 "new york city" t)
      (should (equal (buffer-string) "new york city and new york city")))))

(ert-deftest audio-cpp-review-numbers-validate-cardinal-grammar ()
  (should (= (audio-cpp-parse-number "one million two hundred thirty-four thousand five hundred six")
             1234506))
  (should (= (audio-cpp-parse-number "a hundred and five") 105))
  (should (= (audio-cpp-parse-number "one thousand and five") 1005))
  (should (= (audio-cpp-parse-number "a million and one thousand") 1001000))
  (should (= (audio-cpp-parse-number "1,005") 1005))
  (dolist (invalid '("a" "and" "twenty twenty" "one two" "one thousand million"
                     "one hundred and" "1,2" ""))
    (should-error (audio-cpp-parse-number invalid) :type 'user-error)
    (should-not (audio-cpp-parse-number invalid nil t))))

(ert-deftest audio-cpp-review-numbers-support-decimals-and-preserve-match-data ()
  (dolist (pair '(("42.5" . 42.5) ("forty two point five" . 42.5)
                  ("zero decimal zero five" . 0.05) ("point five" . 0.5)))
    (should (= (audio-cpp-parse-number (car pair)) (cdr pair)))
    (should-error (audio-cpp-parse-number (car pair) t) :type 'user-error))
  (string-match "\\(last\\) \\(twenty three\\) \\(words\\)" "last twenty three words")
  (let ((data (match-data)))
    (should (= (audio-cpp-parse-number "twenty three") 23))
    (should (equal data (match-data)))))

(ert-deftest audio-cpp-review-plain-formatting-stays-within-target ()
  (with-temp-buffer
    (org-mode)
    (insert "*one* _two_ snake_case *outside*")
    (let ((limit (save-excursion
                   (goto-char (point-min))
                   (search-forward " *outside*")
                   (- (point) (length " *outside*")))))
      (should (= (audio-cpp--strip-formatting 1 limit) (1+ (length "one two snake_case"))))
      (should (equal (buffer-string) "one two snake_case *outside*")))))

(ert-deftest audio-cpp-review-plain-formatting-cursor-after-shortened-target ()
  (with-temp-buffer
    (org-mode)
    (insert "*hello*")
    (audio-cpp-cmd-format "plain" "everything")
    (should (equal (buffer-string) "hello"))
    (should (= (point) (point-max)))))

(provide 'audio-cpp-correction-review-test)
;;; audio-cpp-correction-review-test.el ends here
