;;; cmacs-gi-tests.el --- Tests for GObject Introspection bridge -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Zach Podbielniak
;; SPDX-License-Identifier: AGPL-3.0-or-later

;;; Commentary:

;; ERT tests for the CMacs GObject Introspection bridge.
;; Tests cover namespace loading (gi-require), function calling
;; (gi-call), method invocation (gi-method), enum resolution
;; (gi-enum), function listing, and function info retrieval.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'cmacs)
(require 'cmacs-gi)               ; `cmacs-gi-defenum' is a macro

(declare-function cmacs-feature-p "cmacs-glib-tests")
(declare-function cmacs-brigade-call-tool "cmacs-brigade-tools"
                  (wire-name json-args &optional agent allowlist task))

;;; Namespace loading tests

(ert-deftest cmacs-gi-test-require-glib ()
  "Test that loading the GLib typelib succeeds."
  (skip-unless (cmacs-feature-p 'gi))
  (should (gi-require "GLib" "2.0")))

(ert-deftest cmacs-gi-test-require-gio ()
  "Test that loading the Gio typelib succeeds."
  (skip-unless (cmacs-feature-p 'gi))
  (should (gi-require "Gio" "2.0")))

(ert-deftest cmacs-gi-test-require-nonexistent ()
  "Test that loading a nonexistent namespace signals gi-error."
  (skip-unless (cmacs-feature-p 'gi))
  (should-error (gi-require "NonExistentNamespace12345" "1.0")
                :type 'gi-error))

(ert-deftest cmacs-gi-test-require-non-string ()
  "Test that `gi-require' rejects non-string namespace."
  (skip-unless (cmacs-feature-p 'gi))
  (should-error (gi-require 42)
                :type 'wrong-type-argument))

(ert-deftest cmacs-gi-test-require-nil-version ()
  "Test that `gi-require' accepts nil version (latest available)."
  (skip-unless (cmacs-feature-p 'gi))
  (should (gi-require "GLib" nil)))

;;; Function calling tests

(ert-deftest cmacs-gi-test-call-glib-function ()
  "Test calling a simple GLib function via GI."
  (skip-unless (cmacs-feature-p 'gi))
  (gi-require "GLib" "2.0")
  ;; g_get_user_name returns the current username as a string.
  (let ((name (gi-call "GLib" "get_user_name")))
    (should (stringp name))
    (should (> (length name) 0))))

(ert-deftest cmacs-gi-test-call-nonexistent-function ()
  "Test that calling a nonexistent function signals an error."
  (skip-unless (cmacs-feature-p 'gi))
  (gi-require "GLib" "2.0")
  (should-error (gi-call "GLib" "nonexistent_function_xyz")
                :type 'error))

(ert-deftest cmacs-gi-test-call-requires-namespace ()
  "Test that `gi-call' requires at least namespace and function."
  (skip-unless (cmacs-feature-p 'gi))
  (should-error (gi-call "GLib")
                :type 'wrong-number-of-arguments))

(ert-deftest cmacs-gi-test-call-non-string-namespace ()
  "Test that `gi-call' rejects non-string namespace."
  (skip-unless (cmacs-feature-p 'gi))
  (should-error (gi-call 42 "some_function")
                :type 'wrong-type-argument))

(ert-deftest cmacs-gi-test-call-non-string-function ()
  "Test that `gi-call' rejects non-string function name."
  (skip-unless (cmacs-feature-p 'gi))
  (should-error (gi-call "GLib" 42)
                :type 'wrong-type-argument))

(ert-deftest cmacs-gi-test-call-hostname ()
  "Test calling g_get_host_name via GI."
  (skip-unless (cmacs-feature-p 'gi))
  (gi-require "GLib" "2.0")
  (let ((hostname (gi-call "GLib" "get_host_name")))
    (should (stringp hostname))))

;;; Enum resolution tests

(ert-deftest cmacs-gi-test-enum-resolve ()
  "Test resolving a GLib enum value."
  (skip-unless (cmacs-feature-p 'gi))
  (gi-require "GLib" "2.0")
  ;; GLib.ChecksumType.md5 should resolve to an integer.
  (let ((val (gi-enum "GLib" "ChecksumType" "md5")))
    (should (integerp val))
    (should (= val 0))))

(ert-deftest cmacs-gi-test-enum-sha256 ()
  "Test resolving GLib.ChecksumType.sha256."
  (skip-unless (cmacs-feature-p 'gi))
  (gi-require "GLib" "2.0")
  (let ((val (gi-enum "GLib" "ChecksumType" "sha256")))
    (should (integerp val))
    ;; GChecksumType: md5=0, sha1=1, sha256=2, sha512=3, sha384=4
    (should (= val 2))))

(ert-deftest cmacs-gi-test-enum-nonexistent-member ()
  "Test that resolving a nonexistent enum member signals an error."
  (skip-unless (cmacs-feature-p 'gi))
  (gi-require "GLib" "2.0")
  (should-error (gi-enum "GLib" "ChecksumType" "nonexistent_member")
                :type 'error))

(ert-deftest cmacs-gi-test-enum-nonexistent-enum ()
  "Test that resolving a nonexistent enum signals an error."
  (skip-unless (cmacs-feature-p 'gi))
  (gi-require "GLib" "2.0")
  (should-error (gi-enum "GLib" "FakeEnumXYZ" "value")
                :type 'error))

(ert-deftest cmacs-gi-test-enum-requires-strings ()
  "Test that `gi-enum' requires string arguments."
  (skip-unless (cmacs-feature-p 'gi))
  (should-error (gi-enum 1 2 3)
                :type 'wrong-type-argument))

;;; Function listing tests

(ert-deftest cmacs-gi-test-list-functions-glib ()
  "Test that `gi-list-functions' returns a non-empty list for GLib."
  (skip-unless (cmacs-feature-p 'gi))
  (gi-require "GLib" "2.0")
  (let ((funcs (gi-list-functions "GLib")))
    (should (listp funcs))
    (should (> (length funcs) 0))
    ;; All entries should be strings.
    (should (cl-every #'stringp funcs))))

(ert-deftest cmacs-gi-test-list-functions-requires-string ()
  "Test that `gi-list-functions' rejects non-string."
  (skip-unless (cmacs-feature-p 'gi))
  (should-error (gi-list-functions 42)
                :type 'wrong-type-argument))

;;; Function info tests

(ert-deftest cmacs-gi-test-function-info-returns-alist ()
  "Test that `gi-function-info' returns an alist with expected keys."
  (skip-unless (cmacs-feature-p 'gi))
  (gi-require "GLib" "2.0")
  (let ((info (gi-function-info "GLib" "get_user_name")))
    (should (listp info))
    (should (assq 'name info))
    (should (assq 'args info))
    (should (assq 'return-type info))))

(ert-deftest cmacs-gi-test-function-info-nonexistent ()
  "Test that `gi-function-info' returns nil for unknown function."
  (skip-unless (cmacs-feature-p 'gi))
  (gi-require "GLib" "2.0")
  (should-not (gi-function-info "GLib" "nonexistent_xyz_987")))

(ert-deftest cmacs-gi-test-function-info-name-matches ()
  "Test that the name field of function info matches the queried name."
  (skip-unless (cmacs-feature-p 'gi))
  (gi-require "GLib" "2.0")
  (let* ((info (gi-function-info "GLib" "get_host_name"))
         (name (cdr (assq 'name info))))
    (should (equal name "get_host_name"))))

;;; GI method tests

(ert-deftest cmacs-gi-test-method-requires-gobject ()
  "Test that `gi-method' errors when given a non-GObject."
  (skip-unless (cmacs-feature-p 'gi))
  (skip-unless (fboundp 'gobject-new))
  (should-error (gi-method 42 "some_method")
                :type 'error))

(ert-deftest cmacs-gi-test-method-requires-string-method ()
  "Test that `gi-method' requires string method name."
  (skip-unless (cmacs-feature-p 'gi))
  (skip-unless (fboundp 'gobject-new))
  (let ((obj (gobject-new "GObject")))
    (should-error (gi-method obj 42)
                  :type 'wrong-type-argument)))

;; Edge cases
(ert-deftest cmacs-gi-require-empty-namespace ()
  "Requiring empty string namespace should error."
  (skip-unless (fboundp 'gi-require))
  (should-error (gi-require "" nil)))

(ert-deftest cmacs-gi-require-idempotent ()
  "Requiring the same namespace twice should not error."
  (skip-unless (fboundp 'gi-require))
  (gi-require "GLib" nil)
  (gi-require "GLib" nil))

(ert-deftest cmacs-gi-call-wrong-arg-types ()
  "Calling a zero-arg function with extra args silently ignores them."
  (skip-unless (fboundp 'gi-call))
  (gi-require "GLib" nil)
  ;; gi-call only validates that enough args are provided, not that
  ;; there aren't too many — extra args are silently ignored.
  (let ((result (gi-call "GLib" "get_user_name" "extra-arg")))
    (should (stringp result))))

(ert-deftest cmacs-gi-list-functions-returns-strings ()
  "All items in function list should be strings."
  (skip-unless (fboundp 'gi-list-functions))
  (gi-require "GLib" nil)
  (let ((funcs (gi-list-functions "GLib")))
    (dolist (f funcs)
      (should (stringp f)))))

(ert-deftest cmacs-gi-enum-case-sensitive ()
  "Enum member lookup should be case-sensitive."
  (skip-unless (fboundp 'gi-enum))
  (gi-require "GLib" nil)
  ;; Correct: md5, wrong: MD5
  (should-error (gi-enum "GLib" "ChecksumType" "MD5")))

(ert-deftest cmacs-gi-function-info-has-required-keys ()
  "Function info alist should have name, args, and return-type keys."
  (skip-unless (fboundp 'gi-function-info))
  (gi-require "GLib" nil)
  (let ((info (gi-function-info "GLib" "get_user_name")))
    (when info
      (should (assq 'name info))
      (should (assq 'args info))
      (should (assq 'return-type info)))))

;;; Boxed returns and ownership

(ert-deftest cmacs-gi-test-boxed-return-is-usable ()
  "A function returning a boxed struct hands back a value with methods.

`g_main_context_default' returns a GMainContext, a registered boxed
type.  The return marshaller knew objects, enums and scalars and gave
nil for every struct, so nothing that produced a GDateTime, a GBytes
or a GMainContext could be used from Lisp."
  (skip-unless (cmacs-feature-p 'gi))
  (gi-require "GLib" "2.0")
  (let ((ctx (gi-call "GLib" "main_context_default")))
    (should ctx)
    (should-not (gobject-p ctx))
    (should (memq (gi-method ctx "pending") '(t nil)))))

(ert-deftest cmacs-gi-test-boxed-value-passes-as-argument ()
  "A boxed value goes back in as a struct parameter.
`g_main_context_is_owner' takes the context as its instance; a
top-level function taking a struct goes through the same
INTERFACE/STRUCT branch of the argument marshaller."
  (skip-unless (cmacs-feature-p 'gi))
  (gi-require "GLib" "2.0")
  (let ((ctx (gi-call "GLib" "main_context_default")))
    (should (memq (gi-method ctx "is_owner") '(t nil)))))

(ert-deftest cmacs-gi-test-owned-returns-still-arrive ()
  "Strings and objects the callee gives away are released, not lost.
The leak itself is not observable from Lisp; this pins the values
still arriving intact after the release was added."
  (skip-unless (cmacs-feature-p 'gi))
  (gi-require "GLib" "2.0")
  (gi-require "Gio" "2.0")
  (let ((dir (gi-call "GLib" "get_current_dir"))
        (icon (gi-call "Gio" "content_type_get_icon" "text/plain")))
    (should (stringp dir))
    (should (> (length dir) 0))
    (should (gobject-p icon))
    (should (equal (gobject-type-name icon) "GThemedIcon"))))

;;; Full-width integers and arguments given away

(defun cmacs-gi-tests--child (form)
  "Evaluate FORM in a child cmacs where a GLib critical is fatal.
Return (STATUS . OUTPUT)."
  (with-temp-buffer
    (let* ((process-environment (cons "G_DEBUG=fatal-criticals"
                                      process-environment))
           (status (call-process
                    (expand-file-name invocation-name invocation-directory)
                    nil t nil "--batch" "-Q" "--eval" (prin1-to-string form))))
      (cons status (buffer-string)))))

(ert-deftest cmacs-gi-test-transfer-full-argument-is-copied ()
  "An argument the callee keeps is not also freed by its wrapper.
`json_builder_add_value' takes the node over.  It was handed the very
node the Lisp value holds, so the tree and the finalizer both freed
it."
  (skip-unless (cmacs-feature-p 'gi))
  (skip-unless (ignore-errors (gi-require "Json" "1.0") t))
  (let ((result
         (cmacs-gi-tests--child
          '(progn
             (gi-require "Json" "1.0")
             (dotimes (_ 100)
               (let ((builder (gobject-new "JsonBuilder"))
                     (node (gi-call "Json" "from_string" "{\"a\":[1,2]}")))
                 (gi-method builder "begin_array")
                 (gi-method builder "add_value" node)
                 (gi-method builder "end_array")
                 (gi-method builder "get_root")
                 ;; Still ours, and still whole.
                 (gi-method node "get_object"))
               (garbage-collect))
             (princ "child: ok")))))
    (ert-info ((cdr result) :prefix "child output: ")
      (should (eql (car result) 0))
      (should (string-search "child: ok" (cdr result))))))

(ert-deftest cmacs-gi-test-int64-full-width ()
  "64-bit integers past the fixnum range go both ways, or signal."
  (skip-unless (cmacs-feature-p 'gi))
  (skip-unless (ignore-errors (gi-require "Json" "1.0") t))
  (let* ((root (gi-call "Json" "from_string" "[1]"))
         (node (gi-method (gi-method root "get_array") "get_element" 0)))
    (dolist (n (list 0 -1 (1+ most-positive-fixnum) (1- most-negative-fixnum)
                     (1- (expt 2 63)) (- (expt 2 63))))
      (gi-method node "set_int" n)
      (should (= n (gi-method node "get_int"))))
    (should-error (gi-method node "set_int" (expt 2 63))
                  :type 'args-out-of-range)
    ;; An integer for a double, of either kind.
    (gi-method node "set_double" (expt 2 70))
    (should (= (gi-method node "get_double") (expt 2.0 70)))))

;; The arguments are marshalled before the call, so a stream with nothing
;; below it is enough to see one refused.
(ert-deftest cmacs-gi-test-narrow-integers-are-checked ()
  "An integer the argument's type cannot hold signals; it is not cut down.
-1 arrived as 4294967295 in a guint32, and 256 as 0 in a guint8."
  (skip-unless (cmacs-feature-p 'gi))
  (gi-require "Gio" "2.0")
  (let ((stream (gobject-new "GDataOutputStream")))
    (pcase-dolist (`(,method ,min ,max)
                   `(("put_byte" 0 255)
                     ("put_int16" -32768 32767)
                     ("put_uint16" 0 65535)
                     ("put_int32" ,(- (expt 2 31)) ,(1- (expt 2 31)))
                     ("put_uint32" 0 ,(1- (expt 2 32)))))
      (dolist (n (list (1- min) (1+ max) (expt 2 70)))
        (ert-info ((format "%s %d" method n))
          (should (equal (should-error (gi-method stream method n nil))
                         (list 'args-out-of-range n min max)))))
      (should-error (gi-method stream method 1.0 nil)
                    :type 'wrong-type-argument)))
  ;; gchar.
  (should (= (gi-call "GLib" "ascii_toupper" ?a) ?A))
  (should (= (gi-call "GLib" "ascii_toupper" -128) -128))
  (should-error (gi-call "GLib" "ascii_toupper" 128) :type 'args-out-of-range)
  ;; The ends of the range get through.
  (should (gi-call "GLib" "date_valid_julian" (1- (expt 2 32))))
  (should-not (gi-call "GLib" "date_valid_julian" 0))
  (should-error (gi-call "GLib" "date_valid_julian" -1)
                :type 'args-out-of-range))

(ert-deftest cmacs-gi-test-enum-and-flags-range ()
  "Enums are 32 bits signed; flags are 32 bits, spelled either way.
What `gi-enum' returns is always accepted: some masks are negative in
the introspection data."
  (skip-unless (cmacs-feature-p 'gi))
  (gi-require "GLib" "2.0")
  (let ((mask (gi-enum "GLib" "LogLevelFlags" "level_mask")))
    (dolist (flags (list mask (logand mask #xffffffff) 16))
      (should (memq (gi-call "GLib" "log_writer_default_would_drop"
                             flags nil)
                    '(t nil))))
    (dolist (flags (list (expt 2 32) (1- (- (expt 2 31)))))
      (should-error (gi-call "GLib" "log_writer_default_would_drop"
                             flags nil)
                    :type 'args-out-of-range)))
  (skip-unless (ignore-errors (gi-require "Json" "1.0") t))
  (let ((builder (gi-call "Json" "from_string" "[1]"))
        (value (gi-enum "Json" "NodeType" "value")))
    (should-error (gi-method builder "init" (expt 2 32))
                  :type 'args-out-of-range)
    (should-error (gi-method builder "init" (1- (- (expt 2 31))))
                  :type 'args-out-of-range)
    (should (integerp value))))

;;; Types, out arguments, arrays, names

(ert-deftest cmacs-gi-test-type-functions ()
  "\"Type.function\" reaches constructors, statics and methods of types."
  (skip-unless (cmacs-feature-p 'gi))
  (gi-require "Gio" "2.0")
  ;; A struct's constructor, and a method called by name.
  (let ((when (gi-call "GLib" "DateTime.new_utc" 2026 12 25 1 2 3)))
    (should (equal (gi-call "GLib" "DateTime.format" when "%Y") "2026"))
    (should (= (gi-method when "get_month") 12)))
  ;; An interface's function; the object's own class is in no typelib.
  (let ((file (gi-call "Gio" "File.new_for_path" "/tmp/x")))
    (should (gobject-p file))
    (should (equal (gi-method file "get_basename") "x")))
  ;; A method of a parent class.
  (let ((icon (gi-call "Gio" "ThemedIcon.new" "folder")))
    (should (stringp (gi-method icon "to_string"))))
  (should (gi-function-info "Gio" "File.new_for_path"))
  (should-not (gi-function-info "Gio" "File.nonsense")))

(ert-deftest cmacs-gi-test-loads-the-namespace ()
  "`gi-call' loads a namespace nobody asked for yet, or says it cannot."
  (skip-unless (cmacs-feature-p 'gi))
  (should-error (gi-call "NoSuchNamespace9" "x") :type 'gi-error))

(ert-deftest cmacs-gi-test-out-arguments ()
  "What comes out is returned: alone, or in a list after the value."
  (skip-unless (cmacs-feature-p 'gi))
  (gi-require "GLib" "2.0")
  (let ((when (gi-call "GLib" "DateTime.new_utc" 2026 12 25 1 2 3)))
    ;; No value, three of them.
    (should (equal (gi-method when "get_ymd") '(2026 12 25))))
  ;; A value, and an array whose length is not mentioned.
  (let ((file (make-temp-file "cmacs-gi" nil nil "hello")))
    (unwind-protect
        (should (equal (gi-call "GLib" "file_get_contents" file) '(t "hello")))
      (delete-file file)))
  ;; An error is an error, not a value.
  (should-error (gi-call "GLib" "file_get_contents" "/nonexistent/x")
                :type 'gi-error))

(ert-deftest cmacs-gi-test-arrays ()
  "Lists and vectors are arrays, both ways."
  (skip-unless (cmacs-feature-p 'gi))
  (gi-require "GLib" "2.0")
  (should (equal (gi-call "GLib" "build_filenamev" '("a" "b" "c")) "a/b/c"))
  (should (equal (gi-call "GLib" "build_filenamev" ["a" "b"]) "a/b"))
  (should (equal (gi-call "GLib" "strsplit" "x:y:z" ":" -1) '("x" "y" "z")))
  ;; Bytes, with their length.
  (should (equal (gi-call "GLib" "base64_encode" "hello") "aGVsbG8="))
  (should (equal (gi-call "GLib" "base64_encode" '(104 101 108 108 111))
                 "aGVsbG8="))
  (should (equal (gi-call "GLib" "base64_decode" "aGVsbG8=") "hello"))
  (should-error (gi-call "GLib" "base64_encode" '(104 256))
                :type 'args-out-of-range)
  (should-error (gi-call "GLib" "build_filenamev" '("a" 2)))
  (should-error (gi-call "GLib" "build_filenamev" "a") :type 'gi-error))

(ert-deftest cmacs-gi-test-enum-arguments-by-name ()
  "Enumerations and flags take names, with dashes or underscores."
  (skip-unless (cmacs-feature-p 'gi))
  (gi-require "GLib" "2.0")
  (let ((sum (gi-call "GLib" "compute_checksum_for_string" 2 "x" -1)))
    (dolist (type '(sha256 :sha256 "sha256"))
      (should (equal sum (gi-call "GLib" "compute_checksum_for_string"
                                  type "x" -1)))))
  (let ((err (should-error (gi-call "GLib" "compute_checksum_for_string"
                                    'sha257 "x" -1)
                           :type 'gi-error)))
    ;; It says what there is.
    (should (string-search "sha512" (cadr err))))
  (gi-require "Gio" "2.0")
  (dolist (flags '((is-service non_unique) (is_service "non-unique")))
    (let ((app (gi-call "Gio" "Application.new" nil flags)))
      (should (= (gi-method app "get_flags")
                 (logior (gi-enum "Gio" "ApplicationFlags" "is_service")
                         (gi-enum "Gio" "ApplicationFlags" "non_unique")))))))

(ert-deftest cmacs-gi-test-wrong-arguments-do-not-reach-c ()
  "Wrong objects, boxed values and counts signal with the argument's name."
  (skip-unless (cmacs-feature-p 'gi))
  (gi-require "Gio" "2.0")
  (let ((icon (gi-call "Gio" "ThemedIcon.new" "folder"))
        (when (gi-call "GLib" "DateTime.new_utc" 2026 12 25 1 2 3)))
    (should-error (gi-method when "compare" icon) :type 'gi-error)
    (should-error (gi-method when "difference"
                             (gi-call "GLib" "main_context_default"))
                  :type 'gi-error)
    (should-error (gi-call "GLib" "DateTime.format" icon "%Y")
                  :type 'gi-error)
    (let ((err (should-error (gi-method when "format") :type 'gi-error)))
      (should (string-search "format" (cadr err))))))

;;; What is linked into the executable

(defmacro cmacs-gi-tests--libregnum ()
  "Skip unless this build has libregnum and its typelibs."
  '(skip-unless (and (cmacs-feature-p 'gi) (bound-and-true-p IS-CMACS-LIBREGNUM)
                    (executable-find "g-ir-compiler"))))

(ert-deftest cmacs-gi-test-libregnum-is-this-program ()
  "libregnum and graylib are called in the executable, not in a library.
Their typelibs named liblibregnum.so.0, so no function was ever found."
  (cmacs-gi-tests--libregnum)
  (let ((color (gi-call "Graylib" "Color.new" 1 2 3 4))
        (level (gi-call "Libregnum" "Level.new" "My level")))
    (should color)
    (should (equal (gi-method level "get_name") "My level"))
    ;; A method it has from its parent class or itself; out arguments.
    (should (gobject-p (gi-call "Libregnum" "InputManager.get_default")))
    (should (= 2 (length (gi-method (gi-call "Libregnum"
                                             "InputManager.get_default")
                                    "get_mouse_position"))))
    ;; A boxed value of another type is refused.
    (should-error (gi-call "Graylib" "draw_clear_background"
                           (gi-call "Graylib" "Vector2.new" 1 2))
                  :type 'gi-error)
    ;; An array the caller fills in, and one that has to have its length.
    (let ((entity (gi-call "Libregnum" "Entity3D.new" "e")))
      (gi-method entity "set_position" [1 2 3.5])
      (should (equal (gi-method entity "get_position") '(1.0 2.0 3.5)))
      (should-error (gi-method entity "set_position" [1 2])
                    :type 'gi-error)))
  (when (file-readable-p "/proc/self/maps")
    (with-temp-buffer
      (insert-file-contents-literally "/proc/self/maps")
      (should-not (search-forward "liblibregnum" nil t))
      (should-not (search-forward "libgraylib" nil t)))))

(ert-deftest cmacs-gi-test-every-name-in-lisp-exists ()
  "Every literal GI name cmacs's Lisp uses is in the typelib.
The game helpers called functions that never existed, inside an
`ignore-errors'."
  (cmacs-gi-tests--libregnum)
  (let ((seen 0))
    (dolist (file (directory-files
                   (file-name-directory (locate-library "cmacs-gi.el"))
                   t "\\.el\\'"))
      (with-temp-buffer
        (insert-file-contents file)
        (while (re-search-forward
                (concat "(\\(?:cmacs-\\)?gi-call[ \t\n]+"
                        "\"\\(Graylib\\|Libregnum\\)\"[ \t\n]+\"\\([^\"]+\\)\"")
                nil t)
          (let ((ns (match-string 1)) (name (match-string 2)))
            (setq seen (1+ seen))
            (ert-info ((format "%s: %s.%s" file ns name))
              (should (gi-function-info ns name)))))))
    (should (> seen 5))))

;;; Describing things

(ert-deftest cmacs-gi-test-loaded-namespaces ()
  "`gi-loaded-namespaces' names what has been loaded."
  (skip-unless (fboundp 'gi-require))
  (gi-require "Gio" "2.0")
  (let ((names (gi-loaded-namespaces)))
    (should (member "Gio" names))
    ;; Gio needs it.
    (should (member "GLib" names))
    (should-not (member "NonExistentNamespace12345" names))))

(ert-deftest cmacs-gi-test-describe ()
  "`gi-describe' says what a name in a namespace is."
  (skip-unless (fboundp 'gi-require))
  (cl-flet ((get (key info) (cdr (assq key info))))
    (let ((enum (gi-describe "GLib" "ChecksumType")))
      (should (equal (get 'kind enum) "enum"))
      (should (equal (get 'name enum) "ChecksumType"))
      (should (equal (assoc "sha256" (get 'members enum)) '("sha256" . 2))))
    (let ((object (gi-describe "Gio" "SimpleAction")))
      (should (equal (get 'kind object) "object"))
      (should (equal (get 'parent object) "GObject.Object"))
      (should (member "Action" (get 'interfaces object)))
      (should (member "enabled" (get 'properties object)))
      (should (member "activate" (get 'signals object)))
      (should (member "set_enabled" (get 'methods object))))
    (let ((interface (gi-describe "Gio" "File")))
      (should (equal (get 'kind interface) "interface"))
      (should (member "new_for_path" (get 'methods interface))))
    (should (equal (get 'kind (gi-describe "GLib" "DateTime")) "struct"))
    (dolist (name '("get_user_name" "DateTime.new_now_utc"))
      (let ((function (gi-describe "GLib" name)))
        (should (equal (get 'kind function) "function"))
        (should (assq 'return-type function))))
    (should-not (gi-describe "GLib" "NoSuchThing"))
    (should-not (gi-describe "GLib" "DateTime.no_such_thing"))
    (should-error (gi-describe "NonExistentNamespace12345" "X")
                  :type 'gi-error)
    (should-error (gi-describe "GLib" nil) :type 'wrong-type-argument)))

(ert-deftest cmacs-gi-test-describe-tools ()
  "The MCP tools answer with the real primitives behind them."
  (skip-unless (and (fboundp 'gi-require)
                    (require 'cmacs-brigade-tools nil t)))
  (require 'cmacs-gi-tools)
  (gi-require "Gio" "2.0")
  (should (string-match-p "^\"?Gio$" (cmacs-brigade-call-tool
                                     "gi_list_namespaces" "{}")))
  (should (string-search "sha256"
                         (cmacs-brigade-call-tool
                          "gi_describe"
                          "{\"namespace\":\"GLib\",\"symbol\":\"ChecksumType\"}")))
  (should (string-match-p
           "No type or function .NoSuchThing. in GLib"
           (cmacs-brigade-call-tool
            "gi_describe"
            "{\"namespace\":\"GLib\",\"symbol\":\"NoSuchThing\"}"))))

(defvar cmacs-gi-tests-bus-session)
(defvar cmacs-gi-tests-flag-is-service)

(ert-deftest cmacs-gi-test-defenum-defines-the-members ()
  "`cmacs-gi-defenum' defines the constants its docstring promises."
  (skip-unless (fboundp 'gi-require))
  (cmacs-gi-defenum cmacs-gi-tests-bus "Gio" "BusType")
  (should (= cmacs-gi-tests-bus-session (gi-enum "Gio" "BusType" "session")))
  ;; Underscores become hyphens; a set of flags works too.
  (cmacs-gi-defenum cmacs-gi-tests-flag "Gio" "ApplicationFlags")
  (should (= cmacs-gi-tests-flag-is-service
             (gi-enum "Gio" "ApplicationFlags" "is_service")))
  (should-error (cmacs-gi-defenum cmacs-gi-tests-no "Gio" "SimpleAction")))

(provide 'cmacs-gi-tests)
;;; cmacs-gi-tests.el ends here
