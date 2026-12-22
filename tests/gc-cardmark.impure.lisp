
(defun adjacent-barriers ()
  (let ((o (list 1)))
    (setf (car o) (list 100))
    (setf (car o) (make-array 200 :element-type 'fixnum))
    (setf (cdr o) (list 100 2))))

(with-test (:name :adjacent-barrier-elimination-sticky-marks
            :skipped-on (or :gc-stress
                            (:not :soft-card-marks)))
  (let ((pre_verify_gen_0 (extern-alien "pre_verify_gen_0" int)))
   (setf (extern-alien "pre_verify_gen_0" int) 1)
   (loop repeat 1000000
         do (adjacent-barriers))
   (setf (extern-alien "pre_verify_gen_0" int) pre_verify_gen_0)))


;;; The layout of FOO must not get promoted from gen0 to gen1.
;;; Due to random variation, there might be a gc-with-promotion cycle
;;; just after the defstruct. So prevent that.
#+generational (setf (generation-number-of-gcs-before-promotion 0) 1000000)
(defstruct foo x)
(defun get-layouts-for-test ()
  ;; Return a young layout and an old layout
  (vector (sb-kernel:find-layout 'foo)
          (sb-kernel:find-layout 'class)))

(with-test (:name :compact-instance-header-layout
            :skipped-on (or :win32
                            :gc-stress
                            (:not (:and :gencgc :compact-instance-header :soft-card-marks)))
            :fails-on (and :darwin :x86-64)) ;; can't compile the .so
  (unless (probe-file "gc-testlib.so")
    (sb-ext:run-program "sh"
                        `("run-compiler.sh" "-sbcl-pic" "-sbcl-shared"
                          #+darwin ,@'("-flat_namespace" "-undefined" "suppress"  "-mmacosx-version-min=10.7")
                          "-I../src/runtime"
                          "gc-testlib.c" "-o" "gc-testlib.so")
                        :search t
                        :output t :error t))
  (load-shared-object (truename "gc-testlib.so"))
  #+sb-thread (sb-impl::finalizer-thread-stop)
  (let ((v (get-layouts-for-test)))
    (sb-sys:with-pinned-objects (v)
      (alien-funcall (extern-alien "compact_instance_layout_pointer_test"
                                   (function int unsigned))
                     (sb-kernel:get-lisp-obj-address v)))))

(defvar *a*)
(with-test (:name :partially-pinned-boxed-page
                  ;; just cargo-culted from the previous test
            :skipped-on (or :win32
                            :gc-stress
                            (:not (:and :gencgc :compact-instance-header :soft-card-marks)))
            :fails-on (and :darwin :x86-64)) ;; can't compile the .so
  (let ((array (sb-kernel:%make-lisp-obj
                (alien-funcall
                 (extern-alien "setup_pinning_test" (function sb-alien:word)))))
        (print nil))
    (setq *a* array)
    (let ((x (aref array 2)) (y (aref array 4)))
      (when print
        (format t "~&Expecting to pin ~X and ~X~%"
                (sb-kernel:get-lisp-obj-address x)
                (sb-kernel:get-lisp-obj-address y)))
      (sb-sys:with-pinned-objects (x y)
        ;; (setf (extern-alien "gencgc_verbose" int) 4)
        (gc)
        (let* ((index (sb-vm:find-page-index (sb-kernel:get-lisp-obj-address x)))
               (nwords (ash (slot (deref sb-vm::page-table index) 'sb-vm::words-used*) -1))
               (page-base (sb-sys:int-sap (logandc2 (sb-kernel:get-lisp-obj-address x)
                                                    (1- sb-vm:gencgc-page-bytes)))))
          (assert (= nwords (* 12 7)))
          (when print
            (let* ((words-per-row 8)
                   (nlines (ceiling nwords words-per-row))
                   (addr page-base))
              (dotimes (i nlines)
                (format t "~x:~{ ~16x~}~%"
                        (sb-sys:sap-int addr)
                        (loop repeat words-per-row for offset from 0 by sb-vm:n-word-bytes
                              collect (sb-sys:sap-ref-word addr offset)))
                (setf addr (sb-sys:sap+ addr (* words-per-row sb-vm:n-word-bytes))))))
          (assert (= (loop for offset from 0 by 8 repeat nwords
                           count (= (logand (sb-sys:sap-ref-word page-base offset)
                                            sb-vm:widetag-mask)
                                    sb-vm:simple-vector-widetag))
                     2)))))))

;;; Keep generation 0 from promoting, as above. A raw slot and a reference
;;; put these instances on SMALL_MIXED pages when they are copied.
#+gencgc
(progn
  (defstruct mixed-card-object
    value
    (raw 0 :type sb-vm:word))

  (defun mixed-card-pair ()
    ;; Copy enough objects to fill a page. Choose the first object on a
    ;; fresh page and another one at least a full card beyond it.
    (let ((v (make-array (/ sb-vm:gencgc-page-bytes sb-vm:n-word-bytes))))
      (dotimes (i (length v))
        (setf (svref v i) (make-mixed-card-object)))
      (gc :gen 1)
      (sb-sys:without-gcing
        (loop with first and base
              for x across v
              for addr = (sb-kernel:get-lisp-obj-address x)
              for offset = (mod addr sb-vm:gencgc-page-bytes)
              when (<= offset sb-vm:lowtag-mask)
                do (setf first x base (- addr offset))
              when (and first (= base (- addr offset))
                        (>= offset (* 2 sb-vm:gencgc-card-bytes)))
                do (return-from mixed-card-pair (values first x)))))
    (error "Could not find two small mixed objects on separate cards of a page"))

  ;; A variable store always emits the write barrier, even for NIL.
  (defun store-card-value (x value)
    (setf (mixed-card-object-value x) value))

  (defun check-mixed-card-marks (x y)
    (store-card-value x nil)
    (store-card-value y (list 42))
    ;; A raw slot can look just like a pointer. Only VALUE may be fixed up.
    (setf (mixed-card-object-raw y)
          (sb-kernel:get-lisp-obj-address (mixed-card-object-value y)))
    (assert (not (sb-kernel:page-protected-p x)))
    (assert (not (sb-kernel:page-protected-p y)))
    (let ((old-address (mixed-card-object-raw y)))
      (gc)
      (assert (= old-address (mixed-card-object-raw y))))
    (assert (sb-kernel:page-protected-p x))
    (assert (not (sb-kernel:page-protected-p y)))
    ;; Only the later card should be visited this time.
    (gc)
    (assert (equal (mixed-card-object-value y) '(42)))
    #+arm64
    (assert (/= (mixed-card-object-raw y)
                (sb-kernel:get-lisp-obj-address (mixed-card-object-value y))))
    (setf (mixed-card-object-raw y) 0)
    (store-card-value y nil)
    (gc)
    (assert (sb-kernel:page-protected-p y)))

  (when (>= sb-vm:gencgc-page-bytes (* 3 sb-vm:gencgc-card-bytes))
    (with-test (:name :independent-small-mixed-card-marks
                :skipped-on (or :gc-stress (not :soft-card-marks)))
      (multiple-value-bind (x y) (mixed-card-pair)
        (sb-sys:with-pinned-objects (x y)
          (check-mixed-card-marks x y))))

    (with-test (:name :small-mixed-pinned-fillers
                :skipped-on (or :gc-stress (not :soft-card-marks)))
      (multiple-value-bind (x y) (mixed-card-pair)
        ;; Leave a hole spanning card boundaries between the pinned objects.
        ;; Both card walks must still end exactly at their respective limits.
        (sb-sys:with-pinned-objects (x y)
          (gc :gen 2)
          (check-mixed-card-marks x y))))))
