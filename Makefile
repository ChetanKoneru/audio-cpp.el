EMACS ?= emacs

.PHONY: all compile test clean

all: compile test

compile:
	$(EMACS) -Q --batch -L . -L test \
	  --eval '(progn (require (quote bytecomp)) (let ((inhibit-message t) (warning-suppress-types (quote ((emacs))))) (require (quote autoload))) (let ((byte-compile-error-on-warn t)) (dolist (file (quote ("audio-cpp-languages.el" "audio-cpp-commands.el" "audio-cpp-hold.el" "audio-cpp.el" "test/audio-cpp-test.el" "test/audio-cpp-core-test.el"))) (unless (byte-compile-file file) (kill-emacs 1)))))'

test:
	$(EMACS) -Q --batch -L . -L test \
	  -l test/audio-cpp-test.el -l test/audio-cpp-core-test.el \
	  -f ert-run-tests-batch-and-exit

clean:
	rm -f *.elc test/*.elc
