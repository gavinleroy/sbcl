;;;; Matched ordinary Lisp workloads. Load the effect code only in the
;;;; separate handler trials so it cannot change either ordinary workload.
(in-package :cl-user)
(declaim (optimize (speed 3) (safety 1) (debug 1)))

(defparameter *mode* (intern (string-upcase (second *posix-argv*)) :keyword))
(defparameter *trial* (parse-integer (third *posix-argv*)))
(assert (eq (not (eq *mode* :disabled)) (not (null (member :sb-effects *features*)))))
(assert (subsetp '(:arm64 :darwin :sb-thread :gencgc) *features*))
(when (zerop *trial*)
  (format t "~A, ~A ~A, SBCL ~A~%~S~%" (machine-version) (software-type)
          (software-version) (lisp-implementation-version)
          (sort (remove :sb-effects *features*) #'string<))
  (exit))

(sb-alien:load-shared-object (fourth *posix-argv*))
(sb-alien:define-alien-routine "bench_nanoseconds" sb-alien:unsigned-long)
(sb-alien:define-alien-routine "bench_memory" sb-alien:unsigned-long
  (resident sb-alien:int))
(sb-alien:define-alien-routine ("getpid" foreign-pid) sb-alien:int)

(defun record-sample (&rest fields)
  (let ((*print-pretty* nil))
    (prin1 (cons *trial* fields))
    (terpri)))

(defun measure (mode name parameter iterations function &optional (operations 1))
  ;; Timing rows contain totals, including any GC, not rounded rates.
  (funcall function (max 1 (floor iterations 20)))
  (gc :full t)
  (let* ((bytes (get-bytes-consed))
         (gc *gc-real-time*)
         (start (bench-nanoseconds)))
    (funcall function iterations)
    (let ((elapsed (- (bench-nanoseconds) start)))
      (record-sample mode name parameter (* iterations operations)
                     elapsed (- (get-bytes-consed) bytes) (- *gc-real-time* gc)))))

(defvar *value* 0)
(defvar *cleanups* 0)
(defvar *sink*)
(declaim (notinline step-value read-value escape-value make-cell))
(defun step-value (x) (declare (fixnum x)) (the fixnum (1+ x)))
(defun read-value () *value*)
(defun escape-value (x) (throw 'done x))
(defun make-cell (x tail) (cons x tail))

;; Each step consumes the preceding result. Don't put an extra FUNCALL
;; inside the hot loop of a nanosecond-scale benchmark.
(defmacro define-loop (name form)
  `(defun ,name (n)
     (declare (type (integer 1 #.most-positive-fixnum) n))
     (let ((x 0))
       (declare (fixnum x))
       (dotimes (i n) (setq x ,form))
       (assert (= x n)))))

(define-loop ordinary-call (step-value x))
(define-loop ordinary-binding (let ((*value* (1+ x))) (read-value)))
(define-loop ordinary-throw (catch 'done (escape-value (1+ x))))
(define-loop normal-unwind (unwind-protect (step-value x) (incf *cleanups*)))
(define-loop ordinary-unwind
    (catch 'done (unwind-protect (escape-value (1+ x)) (incf *cleanups*))))

(define-condition ping (condition) ())
(defvar *ping* (make-condition 'ping))
(define-loop normal-handler (handler-case (step-value x) (ping () 0)))
(define-loop ordinary-signal
    (handler-case (progn (signal *ping*) 0) (ping () (1+ x))))
(define-loop normal-restart (restart-case (step-value x) (advance (new) new)))
(define-loop ordinary-restart
    (restart-case (invoke-restart 'advance (1+ x)) (advance (new) new)))

(defun ordinary-foreign (n)
  (declare (fixnum n))
  (let ((total 0))
    (declare (fixnum total))
    (dotimes (i n) (incf total (foreign-pid)))
    (assert (= total (* n (foreign-pid))))))

(defun ordinary-allocation (n)
  (declare (fixnum n))
  ;; Keep the lifetime and live set small and identical across builds.
  (dotimes (i n)
    (let ((list nil))
      (dotimes (j 2048) (setf list (make-cell j list)))
      (setf *sink* list)))
  (assert (= (length *sink*) 2048))
  (setf *sink* nil))

(defun ordinary-compile (n)
  (dotimes (i n)
    (let ((fn (compile nil
                       '(lambda (v)
                          (declare (type (simple-array (unsigned-byte 8) (*)) v))
                          (let ((sum 0))
                            (declare (type (unsigned-byte 32) sum))
                            (dotimes (j (length v) sum)
                              (setq sum (logand #xffffffff (+ sum (aref v j))))))))))
      (assert (= 10 (funcall fn #.(make-array 4 :element-type '(unsigned-byte 8)
                                               :initial-contents '(1 2 3 4))))))))

(defun run-ordinary ()
  (let ((cases '((:call 32000000 ordinary-call)
                 (:binding 20000000 ordinary-binding)
                 (:catch-throw 12000000 ordinary-throw)
                 (:unwind-normal 10000000 normal-unwind)
                 (:unwind-protect 6000000 ordinary-unwind)
                 (:handler-normal 8000000 normal-handler)
                 (:handler-case 3000000 ordinary-signal)
                 (:restart-normal 4000000 normal-restart)
                 (:restart-case 1400000 ordinary-restart)
                 (:foreign-getpid 24000000 ordinary-foreign)
                 (:cons 1024 ordinary-allocation 2048)
                 (:cons-with-gc 4096 ordinary-allocation 2048)
                 (:compile 110 ordinary-compile))))
    ;; Balance workload order independently of the build that runs first.
    (dolist (case (if (member (mod *trial* 4) '(0 1)) cases (reverse cases)))
      (destructuring-bind (name n function &optional (operations 1)) case
        (setf *cleanups* 0)
        (measure *mode* name 0 n function operations)
        (when (member name '(:unwind-normal :unwind-protect))
          (assert (= *cleanups* (+ n (floor n 20)))))))))

(ecase *mode*
  ((:enabled :disabled) (run-ordinary))
  (:handlers (load (merge-pathnames "handlers.lisp" *load-truename*))))
