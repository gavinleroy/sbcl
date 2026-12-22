;;;; Loaded only by the effects-enabled handler process.
(in-package :cl-user)
(declaim (optimize (speed 3) (safety 1) (debug 1)))
(import '(sb-effects::deffect sb-effects::handle sb-effects::handle-shallow
          sb-effects::perform sb-effects::resume sb-effects::resume-with
          sb-effects::cancel sb-effects::parked-resumption-count))

(deffect ask ())
(defparameter *boundary-cache* (find-symbol "*CACHED-BOUNDARY*" "SB-EFFECTS"))

;; The replacement really must handle the next request. A final empty
;; RESUME-WITH would understate the shallow cost on a stream of requests.
(defun replace-ask (k)
  (resume-with k 1 (ask (next) (replace-ask next))))

(defmacro with-ask (mode form)
  `(ecase ,mode
     (:deep (handle ,form (ask (k) (resume k 1))))
     (:shallow (handle-shallow ,form (ask (k) (replace-ask k))))))

(declaim (notinline park-one))
(defun park-one (mode)
  (ecase mode
    (:deep (handle (perform 'ask) (ask (k) k)))
    (:shallow (handle-shallow (perform 'ask) (ask (k) k)))))

(defun cancel-one (mode)
  (ecase mode
    (:deep (handle (unwind-protect (perform 'ask) (incf *cleanups*))
             (ask (k) (cancel k))))
    (:shallow (handle-shallow (unwind-protect (perform 'ask) (incf *cleanups*))
                (ask (k) (cancel k))))))

(declaim (notinline park-protected))
(defun park-protected (mode)
  (ecase mode
    (:deep (handle (unwind-protect (perform 'ask) (incf *cleanups*))
             (ask (k) k)))
    (:shallow (handle-shallow (unwind-protect (perform 'ask) (incf *cleanups*))
                (ask (k) k)))))

(defun ask-many (n)
  (loop repeat n sum (perform 'ask)))

(defun bound-asks (depth)
  (if (zerop depth)
      (ask-many 32)
      (let ((*value* depth))
        (prog1 (bound-asks (1- depth))
          (assert (= (read-value) depth))))))

(defun forwarded-asks (mode depth)
  (if (zerop depth)
      (ask-many 32)
      (ecase mode
        (:deep (handle (forwarded-asks mode (1- depth))))
        (:shallow (handle-shallow (forwarded-asks mode (1- depth)))))))

;; Vary the actual operation arity, not the size of an object passed by
;; reference. Consume every fixnum and check the sum in the child.
(defmacro define-payload (name replacement n)
  (let ((args (loop repeat n collect (gensym))))
    `(progn
       (deffect ,name ,args)
       (defun ,replacement (k ,@args)
         (resume-with k (+ 1 ,@args)
           (,name (next ,@args) (,replacement next ,@args))))
       (defun ,name (mode)
         (flet ((body ()
                  (loop repeat 32 sum (perform ',name ,@(make-list n :initial-element 1)))))
           (ecase mode
             (:deep (handle (body) (,name (k ,@args) (resume k (+ 1 ,@args)))))
             (:shallow (handle-shallow (body)
                         (,name (k ,@args) (,replacement k ,@args))))))))))

(define-payload payload-0 replace-0 0)
(define-payload payload-1 replace-1 1)
(define-payload payload-8 replace-8 8)
(define-payload payload-32 replace-32 32)

;; Vary the reply width independently of operation arguments. Consume
;; every result on the child stack without building a list there.
(defmacro define-replies (name n)
  (let ((values (loop for i from 1 to n collect i))
        (vars (loop repeat n collect (gensym))))
    `(defun ,name (mode)
       (labels ((body ()
                  (loop repeat 32 sum
                        (multiple-value-bind (,@vars extra) (perform 'ask)
                          (assert (null extra))
                          (+ 1 ,@vars))))
                (replace-ask (k)
                  (resume-with k (values ,@values)
                    (ask (next) (replace-ask next)))))
         (ecase mode
           (:deep (handle (body) (ask (k) (resume k ,@values))))
           (:shallow (handle-shallow (body) (ask (k) (replace-ask k)))))))))

(define-replies replies-0 0)
(define-replies replies-1 1)
(define-replies replies-2 2)
(define-replies replies-8 8)
(define-replies replies-32 32)

;; Measure a single handler lifetime. Consume the results on its parent
;; without consing. The non-tail case crosses both return paths.
(defmacro define-returns (name n)
  (let ((values (loop for i from 1 to n collect i))
        (vars (loop repeat n collect (gensym))))
    `(defun ,name (mode path)
       (multiple-value-bind (,@vars extra)
           (ecase path
             (:body (with-ask mode (values ,@values)))
             (:clause
              (ecase mode
                (:deep (handle (perform 'ask)
                         (ask (k) (declare (ignore k)) (values ,@values))))
                (:shallow (handle-shallow (perform 'ask)
                            (ask (k) (declare (ignore k)) (values ,@values))))))
             (:non-tail
              (ecase mode
                (:deep (handle (progn (perform 'ask) (values ,@values))
                         (ask (k) (multiple-value-prog1 (resume k 1) (incf *cleanups*)))))
                (:shallow (handle-shallow (progn (perform 'ask) (values ,@values))
                            (ask (k) (multiple-value-prog1 (resume-with k 1)
                                       (incf *cleanups*))))))))
         (assert (null extra))
         (+ 1 ,@vars)))))

(define-returns returns-0 0)
(define-returns returns-1 1)
(define-returns returns-2 2)
(define-returns returns-8 8)
(define-returns returns-32 32)

;; Select the last clause every time. A shallow stream installs the
;; whole table again on each reply, including the last one.
(defmacro define-clause-table (name width)
  (let* ((others (loop repeat (1- width) collect (gensym "OTHER")))
         (misses (loop for op in others
                       collect `(,op (k) (declare (ignore k)) (error "Wrong clause."))))
         (shallow `(,@misses (ask (k) (again k)))))
    `(progn
       ,@(loop for op in others collect `(deffect ,op ()))
       (defun ,name (mode stream)
         (labels ((again (k) (resume-with k 1 ,@shallow)))
           (if stream
               (ecase mode
                 (:deep (handle (ask-many 32) ,@misses (ask (k) (resume k 1))))
                 (:shallow (handle-shallow (ask-many 32) ,@shallow)))
               (ecase mode
                 (:deep (handle 1 ,@misses (ask (k) (resume k 1))))
                 (:shallow (handle-shallow 1 ,@shallow)))))))))

(define-clause-table table-2 2)
(define-clause-table table-4 4)
(define-clause-table table-8 8)
(define-clause-table table-16 16)

(defun time-handlers (mode)
  (flet ((run (name function &optional (parameter 0) (n 2400) (ops 1) (result ops))
           (measure mode name parameter n
                    (lambda (iterations)
                      (let ((before *cleanups*))
                        (dotimes (i iterations) (assert (eql result (funcall function))))
                        (when (or (eq result :cancelled) (eq name :non-tail))
                          (assert (= iterations (- *cleanups* before))))))
                    ops)
           (assert (zerop (parked-resumption-count)))))
    ;; Separate the fixed driver cost, larger tables, and a second live
    ;; driver from the cost of a handle the compiler cannot prove local.
    (run :empty (lambda () (ecase mode
                             (:deep (handle 1))
                             (:shallow (handle-shallow 1)))))
    (run :entry (lambda () (with-ask mode 1)))
    (run :two-clauses
         (lambda ()
           (ecase mode
             (:deep (handle 1
                      (ask (k) (resume k 1))
                      (payload-0 (k) (resume k 2))))
             (:shallow (handle-shallow 1
                         (ask (k) (resume-with k 1))
                         (payload-0 (k) (resume-with k 2)))))))
    (run :nested-entry (lambda () (with-ask mode (with-ask mode 1))))
    (run :local-immediate
         (lambda ()
           (ecase mode
             (:deep (handle (perform 'ask) (ask (k) (resume k 1))))
             (:shallow (handle-shallow (perform 'ask) (ask (k) (resume-with k 1)))))))
    (run :immediate (lambda () (with-ask mode (perform 'ask))))
    (run :delayed (lambda ()
                    (let ((k (park-one mode)))
                      (if (eq mode :deep) (resume k 1) (replace-ask k)))))
    (run :cancel (lambda () (cancel-one mode)) 0 2400 1 :cancelled)
    (run :delayed-cancel (lambda () (cancel (park-protected mode))) 0 2400 1 :cancelled)
    ;; Same computation, with no Lisp boundary available on entry.
    (run :cold-delayed (lambda ()
                         (when *boundary-cache* (setf (symbol-value *boundary-cache*) nil))
                         (let ((k (park-one mode)))
                           (if (eq mode :deep) (resume k 1) (replace-ask k)))))
    (run :cold-delayed-cancel (lambda ()
                                (when *boundary-cache* (setf (symbol-value *boundary-cache*) nil))
                                (cancel (park-protected mode))) 0 2400 1 :cancelled)
    (loop for n in '(2 4 8 16)
          for fn in (list #'table-2 #'table-4 #'table-8 #'table-16)
          do (run :table-entry (lambda () (funcall fn mode nil)) n 4096)
             (run :table-stream (lambda () (funcall fn mode t)) n 640 32))
    (dolist (n '(8 32 128))
      (run :stream (lambda () (with-ask mode (ask-many n))) n (ceiling 32768 n) n))
    (dolist (depth '(0 16 128))
      (run :bindings (lambda () (with-ask mode (bound-asks depth))) depth 640 32))
    (dolist (depth '(0 1 4 8))
      (run :forward (lambda () (with-ask mode (forwarded-asks mode depth)))
           depth (ceiling 640 (1+ depth)) 32))
    (loop for n in '(0 1 8 32)
          for fn in (list #'payload-0 #'payload-1 #'payload-8 #'payload-32)
          do (run :payload (lambda () (funcall fn mode)) n 640 32 (* 32 (1+ n))))
    (loop for n in '(0 1 2 8 32)
          for fn in (list #'replies-0 #'replies-1 #'replies-2 #'replies-8 #'replies-32)
          do (run :replies (lambda () (funcall fn mode)) n 640 32
                  (* 32 (1+ (truncate (* n (1+ n)) 2)))))
    (dolist (path '(:body :clause :non-tail))
      (loop for n in '(0 1 2 8 32)
            for fn in (list #'returns-0 #'returns-1 #'returns-2 #'returns-8 #'returns-32)
            do (run path (lambda () (funcall fn mode path)) n 4096 1
                    (1+ (truncate (* n (1+ n)) 2)))))))

;; Time the two halves independently. Consume oldest first to exercise
;; lookup and removal from a nonempty registry. No collection between them.
(defun time-queue (mode count)
  (let ((handles (make-array count)) (capture 0) (finish 0))
    (gc :full t)
    (let ((gc *gc-real-time*))
      (dotimes (batch (/ 2048 count))
        (let ((start (bench-nanoseconds)))
          (dotimes (i count) (setf (aref handles i) (park-one mode)))
          (let ((middle (bench-nanoseconds)))
            (dotimes (i count)
              (let ((k (shiftf (aref handles i) nil)))
                (assert (= 1 (if (eq mode :deep) (resume k 1) (replace-ask k))))))
            (incf finish (- (bench-nanoseconds) middle))
            (incf capture (- middle start)))))
      (assert (= gc *gc-real-time*))
      (assert (zerop (parked-resumption-count)))
      (record-sample :queue mode count 2048 capture finish))))

;; Inspect the parent at the last clause, separately from timed runs.
;; A single native child need not imply a bounded Lisp driver stack.
(defun inactive-count ()
  (loop for p = (sb-vm::current-thread-offset-sap sb-vm::thread-inactive-stacks-slot)
          then (sb-sys:sap-ref-sap p 0)
        until (zerop (sb-sys:sap-int p)) count t))

(defun probe-tail (mode n)
  (let ((control (sb-sys:sap-int (sb-kernel:current-sp)))
        (bindings (sb-sys:sap-int (sb-kernel:binding-stack-pointer-sap)))
        (remaining n))
    (labels ((clause (k)
               (when (zerop (decf remaining))
                 (record-sample :tail mode n
                                (length sb-effects::*resumptions*) (inactive-count)
                                (- (sb-sys:sap-int (sb-kernel:current-sp)) control)
                                (- (sb-sys:sap-int (sb-kernel:binding-stack-pointer-sap))
                                   bindings)))
               (if (eq mode :deep)
                   (resume k 1)
                   (resume-with k 1 (ask (next) (clause next))))))
      (assert (= n (ecase mode
                     (:deep (handle (ask-many n) (ask (k) (clause k))))
                     (:shallow (handle-shallow (ask-many n) (ask (k) (clause k)))))))
      (assert (and (zerop remaining) (null sb-effects::*resumptions*)
                   (zerop (inactive-count)))))))

(defun memory-trial (mode count)
  (let ((handles (make-array count :initial-element nil)))
    (gc :full t)
    (let ((v (bench-memory 0)) (r (bench-memory 1)) (h (sb-kernel:dynamic-usage)))
      (assert (and (plusp v) (plusp r)))
      (dotimes (i count) (setf (aref handles i) (park-one mode)))
      (assert (= count (parked-resumption-count) (inactive-count)))
      ;; Sample before and after GC to detect pages made resident by
      ;; scrubbing the unused tail of each parked control stack.
      (let ((dv (- (bench-memory 0) v)) (initial (- (bench-memory 1) r)))
        (flet ((pause (kind)
                 (let ((gc *gc-real-time*) (start (bench-nanoseconds)))
                   (if (eq kind :full) (gc :full t) (gc :gen 0))
                   (record-sample :pause mode count kind (- (bench-nanoseconds) start)
                                  (- *gc-real-time* gc)))))
          (pause :first)
          (dotimes (i 5) (pause :young))
          (dotimes (i 5) (pause :full)))
        (let ((dr (- (bench-memory 1) r))
              (dh (- (sb-kernel:dynamic-usage) h)))
          (dotimes (i count)
            (assert (eq :cancelled (cancel (shiftf (aref handles i) nil)))))
          (assert (zerop (parked-resumption-count)))
          (assert (zerop (inactive-count)))
          (gc :full t)
          (record-sample :memory mode count dv initial dr dh
                         (- (bench-memory 0) v) (- (bench-memory 1) r)
                         (- (sb-kernel:dynamic-usage) h)))))))

(dolist (mode (if (oddp *trial*) '(:shallow :deep) '(:deep :shallow)))
  (time-handlers mode)
  (dolist (n '(1 8 32)) (time-queue mode n))
  (dolist (n '(1 8 32 128 512)) (probe-tail mode n))
  (dolist (n (if (oddp *trial*) '(0 1 8 32) '(32 8 1 0))) (memory-trial mode n)))
