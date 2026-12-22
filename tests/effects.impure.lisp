;;;; Deep and shallow handlers on native stacks.

(in-package :cl-user)

#-sb-effects (invoke-restart 'run-tests::skip-file)

(eval-when (:compile-toplevel :load-toplevel :execute)
  (import '(sb-effects::deffect sb-effects::perform
            sb-effects::handle sb-effects::resume
            sb-effects::handle-shallow sb-effects::resume-with
            sb-effects::discontinue sb-effects::discontinue-with sb-effects::cancel)))

;;; A clause that ignores its resumption leaves the computation
;;; suspended. The compiler may release it at once when it can prove
;;; that nothing else holds the resumption, so interpreted and compiled
;;; runs differ in how many computations are suspended at any moment.
;;; Tests that count them start from none.
(defun release-leaked ()
  (dolist (k (sb-effects:list-resumptions))
    (sb-effects:cancel k)))

(deffect ask ())
(deffect :ask ())
(deffect emit (value))
(deffect pair (left right))
(deffect eight (a b c d e f g h))

(defun ask-twice ()
  (list (perform 'ask) (perform 'ask)))

(with-test (:name :operation-argument-order)
  ;; Exercise both register and stack arguments, including multiple-value
  ;; forms in single-value positions. The operation is evaluated first.
  (let* ((shared (list :shared))
         (problem (make-condition 'simple-error))
         (args (vector 'eight nil :cancel shared problem 1.5d0 #\z shared (ash 1 80)))
         (index 0))
    (flet ((next () (values (aref args (1- (incf index))) :ignored)))
      (let ((result
              (handle-shallow
                  (handle (perform (next) (next) (next) (next) (next)
                                   (next) (next) (next) (next)))
                (eight (k a b c d e f g h)
                  (assert (eq c g))
                  (resume-with k (vector a b c d e f g h))))))
        (assert (= index 9))
        (assert (every #'eql result (subseq args 1)))))
    ;; An indirect call supplies its own list. Do not consume or modify it.
    (let ((values (coerce (subseq args 1) 'list)))
      (assert (equal values
                     (handle (apply #'perform 'eight values)
                       (eight (k a b c d e f g h)
                         (resume k (list a b c d e f g h))))))
      (assert (every #'eql values (subseq args 1))))))

(with-test (:name :operation-argument-arity)
  ;; A conflicting definition must not change the driver's copy length.
  (assert (eq 'pair (eval '(deffect pair (a b)))))
  (assert (handler-case (progn (eval '(deffect pair (a))) nil)
            (simple-error () t)))
  (let ((calls 0))
    (assert (equal '(:a :b)
                   (handle
                       (progn
                         (assert (handler-case (progn (perform 'pair 1) nil)
                                   (simple-error () t)))
                         (assert (handler-case (progn (perform 'pair 1 2 3) nil)
                                   (simple-error () t)))
                         (multiple-value-list (perform 'pair :a :b)))
                     (pair (k x y) (incf calls) (resume k x y)))))
    (assert (= calls 1))))

(with-test (:name :unhandled-arguments-outlive-stack)
  (let* ((object (list :payload))
         (condition
           (handle
               (handler-case (perform 'eight object nil 3 4 5 6 7 object)
                 (sb-effects::unhandled-effect (c)
                   (assert (not (stack-allocated-p (sb-effects::effect-arguments c))))
                   c)))))
    ;; Retire and reuse the stack that held the original arguments.
    (assert (eq :other (handle (perform 'emit :other) (emit (k x) (resume k x)))))
    (gc :full t)
    (let ((arguments (sb-effects::effect-arguments condition)))
      (assert (eq 'eight (sb-effects::effect-operation condition)))
      (assert (equal arguments (list object nil 3 4 5 6 7 object)))
      (assert (eq object (first arguments)))
      (assert (eq object (eighth arguments))))))

(with-test (:name :fixed-arity-argument-allocation :skipped-on :interpreter)
  ;; Include a forwarded stream and repeated shallow replacement. Region
  ;; accounting and the fixed setup cost fit well below one cons/request.
  (locally (declare (optimize (speed 3) (debug 1)))
    (let ((n 16384))
      (labels ((requests ()
                 (loop repeat n sum (perform 'eight 1 2 3 4 5 6 7 8)))
               (replace-eight (k a b c d e f g h)
                 (resume-with k (+ a b c d e f g h)
                   (eight (next a b c d e f g h)
                     (replace-eight next a b c d e f g h)))))
        (dolist (mode '(:deep :shallow))
          (gc :gen 0)
          (let ((before (get-bytes-consed)))
            (assert (= (* n 36)
                       (ecase mode
                         (:deep (handle (handle-shallow (requests))
                                  (eight (k a b c d e f g h)
                                    (resume k (+ a b c d e f g h)))))
                         (:shallow (handle-shallow (requests)
                                     (eight (k a b c d e f g h)
                                       (replace-eight k a b c d e f g h)))))))
            (assert (< (- (get-bytes-consed) before) (* n 8)))))))))

;; Keep the number of results unknown at the RESUME-WITH site.
(declaim (notinline effect-test-values))
(defun effect-test-values (values)
  (values-list values))

(with-test (:name :multiple-value-resumption-order)
  ;; Validate replacements only after the value form, even when it
  ;; supplies zero values. A failed validation must leave K usable.
  (let ((order nil) (object (list :shared)))
    (assert
     (equal (list object nil :cancel object)
            (handle-shallow (multiple-value-list (perform 'ask))
              (ask (k)
                (assert (handler-case
                            (progn
                              (resume-with k (progn (push :attempt order) (values))
                                (emit (next) (cancel next)))
                              nil)
                          (simple-error () t)))
                (resume-with (progn (push :handle order) (values k :extra))
                             (progn (push :input order) (values object nil :cancel object))
                  (ask (next) (cancel next))
                  (emit (next x) (resume-with next x)))))))
    (assert (equal order '(:input :handle :attempt)))))

(with-test (:name :parked-multiple-value-resumption)
  (let* ((object (list :shared))
         (inputs (list* object nil :error (make-condition 'simple-error) (ash 1 100)
                        ;; Five values precede these and one follows.
                        ;; Stay within what this build can return.
                        (loop for i below (min 128 (- multiple-values-limit 8))
                              collect i into xs
                              finally (return (nconc xs (list object)))))))
    (dolist (mode '(:deep :shallow))
      (let ((k (if (eq mode :deep)
                   (handle (perform 'ask) (ask (k) k))
                   (handle-shallow (perform 'ask) (ask (k) k)))))
        (gc :full t)
        (let ((results (multiple-value-list
                        (if (eq mode :deep)
                            (apply #'resume k inputs)
                            (resume-with k (effect-test-values inputs))))))
          (assert (= (length results) (length inputs)))
          (assert (every #'eql results inputs)))
        (assert (handler-case (progn (cancel k) nil)
                  (sb-effects::consumed-resumption () t)))))))

(with-test (:name :multiple-value-resumption-escape)
  ;; Sending K as data must disqualify it from stack allocation. Test
  ;; both the direct transfer and the unknown-count MV call.
  (let ((handles
          (list (handle (nth-value 1 (perform 'ask))
                  (ask (k) (resume k :first k :last)))
                (handle-shallow (nth-value 1 (perform 'ask))
                  (ask (k) (resume-with k (values :first k :last))))
                (handle (nth-value 1 (perform 'ask))
                  (ask (k) (multiple-value-call #'resume k
                             (effect-test-values (list :first k :last))))))))
    (gc :full t)
    (dolist (k handles)
      (assert (not (stack-allocated-p k)))
      (assert (handler-case (progn (cancel k) nil)
                (sb-effects::consumed-resumption () t))))))

(with-test (:name :multiple-value-call-resume-fallback)
  ;; The first form can deliver more than just K or no arguments at all.
  (assert (equal '(1 2 3)
                 (handle (multiple-value-list (perform 'ask))
                   (ask (k) (multiple-value-call #'resume (values k 1) (values 2 3))))))
  (assert (equal '(4 5)
                 (handle (multiple-value-list (perform 'ask))
                   (ask (k) (multiple-value-call #'resume (values) (values k 4 5))))))
  (locally (declare (notinline resume))
    (assert (equal '(6 7)
                   (handle (multiple-value-list (perform 'ask))
                     (ask (k) (multiple-value-call #'resume k (effect-test-values '(6 7))))))))
  (locally (declare (sb-ext:disable-package-locks resume))
    (flet ((resume (k &rest inputs) (cons k inputs)))
      (let ((k :local))
        (assert (equal '(:local 8 9)
                       (multiple-value-call #'resume k (effect-test-values '(8 9)))))))))

(with-test (:name :multiple-value-resumption-allocation :skipped-on :interpreter)
  ;; Consume every value without constructing a list at either endpoint.
  ;; The bound allows for setup and region rounding but excludes even a
  ;; single cons or heap resumption handle on every iteration.
  (locally (declare (optimize (speed 3) (debug 1)))
    (let ((n 16384))
      (labels ((requests ()
                 (loop repeat n sum
                       (multiple-value-bind (a b c d e f g h) (perform 'ask)
                         (+ a b c d e f g h))))
               (shallow (k)
                 (resume-with k (values 1 2 3 4 5 6 7 8)
                   (ask (next) (shallow next))))
               (dynamic-shallow (k)
                 (resume-with k (effect-test-values '(1 2 3 4 5 6 7 8))
                   (ask (next) (dynamic-shallow next)))))
        (dolist (mode '(:deep :shallow :dynamic-deep :dynamic-shallow))
          (gc :gen 0)
          (let ((before (get-bytes-consed)))
            (assert (= (* n 36)
                       (ecase mode
                         (:deep (handle (requests) (ask (k) (resume k 1 2 3 4 5 6 7 8))))
                         (:shallow (handle-shallow (requests) (ask (k) (shallow k))))
                         (:dynamic-deep
                          (handle (handle-shallow (requests))
                            (ask (k) (multiple-value-call #'resume k
                                       (effect-test-values '(1 2 3 4 5 6 7 8))))))
                         (:dynamic-shallow
                          (handle-shallow (handle (requests))
                            (ask (k) (dynamic-shallow k)))))))
            (assert (< (- (get-bytes-consed) before) (* n 8)))))))))

(with-test (:name :resumption-input-tags)
  ;; Forward both the input kind and the payload. User data can look
  ;; exactly like cancellation, an injected condition or a value list.
  (dolist (input (list nil '(nil) '(:cancel) '(:one) '(:values) '(:error)
                       '(:redispatch) '((1 2)) (list (make-condition 'simple-error))
                       '(nil :cancel 3 4 5 6)))
    (assert (equal input
                   (handle (handle-shallow (multiple-value-list (perform 'ask)))
                     (ask (k) (apply #'resume k input)))))
    (let ((order nil))
      (assert (equal input
                     (handle-shallow (handle (multiple-value-list (perform 'ask)))
                       (ask (k)
                         (resume-with (progn (push :k order) k)
                                      (progn (push :input order) (effect-test-values input)))))))
      (assert (equal order '(:input :k))))))

(deffect nil ())

(with-test (:name :singleton-replacement-and-retry)
  ;; Even NIL is a valid operation name. A refused attachment must
  ;; restore the claim and discard the proposed replacement.
  (assert (equal '(:first :second :third)
                 (handle-shallow
                     (list (perform 'ask) (perform nil) (perform 'emit :third))
                   (ask (k)
                     (assert (handler-case
                                 (sb-sys:without-gcing
                                   (resume-with k :wrong
                                     (ask (stale) (cancel stale))))
                               (sb-effects::effect-barrier () t)))
                     (assert (handler-case (progn (resume k nil) nil)
                               (sb-effects::wrong-resumption-mode () t)))
                     (resume-with k :first
                       (nil (second)
                         (resume-with second :second
                           (ask (unused) (cancel unused))
                           (emit (third value) (resume-with third value))))))))))

(defun resume-allocation-stream (k)
  (declare (optimize (speed 3) (debug 1)))
  (resume-with k (effect-test-values '(1))
    (ask (next) (resume-allocation-stream next))))

(with-test (:name :tail-resumption-allocation :skipped-on :interpreter)
  ;; Allow for setup, region accounting and the first (global) call to
  ;; RESUME-ALLOCATION-STREAM. A heap handle per request costs 32 bytes.
  (let ((n 32768))
    (flet ((requests () (loop repeat n sum (perform 'ask))))
      (dolist (mode '(:deep :shallow))
        (gc :gen 0)
        (let ((before (get-bytes-consed)))
          (assert (= n (ecase mode
                         (:deep (handle (requests) (ask (k) (resume k 1))))
                         (:shallow
                          (handle-shallow (requests)
                            (ask (k) (resume-allocation-stream k)))))))
          (assert (< (- (get-bytes-consed) before) (* n 4))))))))

;; Inspect the driver's entry without adding an unknown call on K to
;; the clause we are testing. Never let a stack handle leave its extent.
(declaim (notinline stack-resumption-active-p))
(defun stack-resumption-active-p ()
  (stack-allocated-p (caar sb-effects::*resumptions*)))

(with-test (:name :stack-resumption-one-shot :skipped-on :interpreter)
  (locally (declare (optimize (speed 3) (debug 1)))
    (let ((cleanups 0))
      (assert
       (eq :spent
           (handle (unwind-protect (perform 'ask) (incf cleanups))
             (ask (k)
               (assert (stack-resumption-active-p))
               (gc :gen 0)
               (assert (= 42 (resume k 42)))
               (gc :full t)
               (handler-case (cancel k)
                 (sb-effects::consumed-resumption () :spent))))))
      (assert (= cleanups 1))
      (assert
       (eq :spent
           (handle-shallow (unwind-protect (ask-twice) (incf cleanups))
             (ask (k)
               (assert (stack-resumption-active-p))
               (assert (handler-case (progn (resume k nil) nil)
                         (sb-effects::wrong-resumption-mode () t)))
               (assert (equal '(1 2)
                              (resume-with k 1
                                (ask (next)
                                  (assert (stack-resumption-active-p))
                                  (gc :full t)
                                  (resume-with next 2)))))
               (handler-case (resume-with k 3)
                 (sb-effects::consumed-resumption () :spent))))))
      (assert (= cleanups 2))
      (assert (null sb-effects::*resumptions*)))))

(with-test (:name :stack-resumption-cancel-and-discontinue :skipped-on :interpreter)
  (locally (declare (optimize (speed 3) (debug 1)))
    (let ((cleanups 0) (problem (make-condition 'simple-error)))
      (assert
       (eq :spent
           (handle (unwind-protect (perform 'ask) (incf cleanups))
             (ask (k)
               (assert (stack-resumption-active-p))
               (assert (eq :cancelled (cancel k)))
               (handler-case (resume k nil)
                 (sb-effects::consumed-resumption () :spent))))))
      (assert
       (eq :spent
           (handle-shallow
               (unwind-protect
                    (handler-case (perform 'ask) (simple-error (c) c))
                 (incf cleanups))
             (ask (k)
               (assert (stack-resumption-active-p))
               (assert (eq problem (discontinue-with k problem)))
               (handler-case (cancel k)
                 (sb-effects::consumed-resumption () :spent))))))
      (assert (= cleanups 2)))))

(declaim (notinline return-handle))
(defun return-handle (k)
  (assert (not (stack-allocated-p k)))
  (values k :extra))

(with-test (:name :resumption-escape-paths)
  (release-leaked)
  ;; An input value, even to the same K, can reach arbitrary child code.
  ;; A captured K can escape even if all its uses are transfers.
  (let ((deep (handle (perform 'ask) (ask (k) (resume k k))))
        (shallow (handle-shallow (perform 'ask) (ask (k) (resume-with k k))))
        (closure (handle (perform 'ask)
                   (ask (k)
                     (assert (not (stack-resumption-active-p)))
                     (lambda () (resume k nil)))))
        (unknown (handle-shallow (perform 'ask) (ask (k) (return-handle k)))))
    (gc :full t)
    (dolist (handle (list deep shallow))
      (assert (not (stack-allocated-p handle)))
      (assert (handler-case (progn (cancel handle) nil)
                (sb-effects::consumed-resumption () t))))
    ;; An unused handle that left its clause keeps the computation
    ;; suspended, whatever else the clause returned.
    (assert (not (stack-allocated-p unknown)))
    (assert (= 2 (sb-effects::parked-resumption-count)))
    (assert (eq :cancelled (cancel unknown)))
    (assert (null (funcall closure)))
    (assert (handler-case (progn (funcall closure) nil)
              (sb-effects::consumed-resumption () t)))
    (assert (zerop (sb-effects::parked-resumption-count)))))

(with-test (:name :replacement-captures-spent-resumption)
  ;; The replacement runs on the next driver iteration. K must survive
  ;; that tail transfer even though both of its uses are transfers.
  (assert (equal '(1 2)
                 (handle-shallow (ask-twice)
                   (ask (k)
                     (assert (not (stack-resumption-active-p)))
                     (resume-with k 1
                       (ask (next)
                         (gc :full t)
                         (assert (handler-case (progn (cancel k) nil)
                                   (sb-effects::consumed-resumption () t)))
                         (resume-with next 2))))))))

(defvar *effect-test-handle*)

(with-test (:name :implicitly-exposed-resumption)
  ;; Special parameters are observable even without a lexical reference.
  (let ((old (handle (perform 'ask)
               (ask (*effect-test-handle*)
                 (values (symbol-value '*effect-test-handle*) :extra)))))
    (assert (not (stack-allocated-p old)))
    (assert (eq :cancelled (cancel old)))
    (assert (handler-case (progn (cancel old) nil)
              (sb-effects::consumed-resumption () t)))))

(with-test (:name :tail-resumption-values)
  ;; A driver's internal action must be distinct from all user values.
  (flet ((body ()
           (assert (null (multiple-value-list (perform 'ask))))
           (assert (equal '(1 2 3 4 5 6)
                          (multiple-value-list (perform 'pair 1 2))))
           (values :redispatch nil :done)))
    (assert (equal '(:redispatch nil :done)
                   (multiple-value-list
                    (handle (body)
                      (ask (k) (resume k))
                      (pair (k a b) (resume k a b 3 4 5 6))))))
    (assert (equal '(:redispatch nil :done)
                   (multiple-value-list
                    (handle-shallow (body)
                      (ask (k)
                        (resume-with k (values)
                          (pair (s a b) (resume-with s (values a b 3 4 5 6))))))))))
  (assert (null (multiple-value-list
                 (handle (progn (perform 'ask) (values))
                   (ask (k) (resume k))))))
  (assert (eq :redispatch
              (handle (perform 'ask)
                (ask (k) (declare (ignore k)) :redispatch)))))

(with-test (:name :handler-return-values)
  (let ((shared (list :shared)))
    (dolist (input (list nil '(nil) '(:cancelled) '(:redispatch) '(0 1)
                         (list shared :redispatch nil :cancelled shared (ash 1 90))
                         (loop for i below (min 257 (1- multiple-values-limit))
                               collect i)))
      (dolist (mode '(:shallow :deep))
        (let ((after 0))
          (flet ((finish () (effect-test-values input)))
            (assert (equal input
                           (multiple-value-list
                            (if (eq mode :deep)
                                (handle (handle-shallow (finish)))
                                (handle-shallow (handle (finish)))))))
            (assert (equal input
                           (multiple-value-list
                            (if (eq mode :deep)
                                (handle (progn (perform 'ask) (finish))
                                  (ask (k) (multiple-value-prog1 (resume k nil)
                                             (incf after))))
                                (handle-shallow (progn (perform 'ask) (finish))
                                  (ask (k) (multiple-value-prog1 (resume-with k nil)
                                             (incf after))))))))
            (assert (= 1 after))
            (assert (equal input
                           (multiple-value-list
                            (if (eq mode :deep)
                                (handle (perform 'ask)
                                  (ask (k) (declare (ignore k)) (finish)))
                                (handle-shallow (perform 'ask)
                                  (ask (k) (declare (ignore k)) (finish)))))))))))))

(with-test (:name :handler-return-handoff)
  (release-leaked)
  ;; An unused handle requests a handoff along with any other values.
  (dolist (mode '(:deep :shallow))
    (let ((results (multiple-value-list
                    (if (eq mode :deep)
                        (handle (perform 'ask) (ask (k) (values k nil)))
                        (handle-shallow (perform 'ask) (ask (k) (values k nil)))))))
      (assert (= 2 (length results)))
      (assert (null (second results)))
      (assert (= 1 (sb-effects::parked-resumption-count)))
      (gc :full t)
      (assert (eq :cancelled (cancel (first results))))
      (assert (zerop (sb-effects::parked-resumption-count)))
      (assert (handler-case (progn (cancel (first results)) nil)
                (sb-effects::consumed-resumption () t))))))

(with-test (:name :fixed-handler-allocation :skipped-on :interpreter)
  ;; Warm the per-thread mapping and driver first. A single cons per
  ;; lifetime would exceed this bound even with region rounding.
  (locally (declare (optimize (speed 3) (debug 1)))
    (flet ((batch (mode path n)
             (dotimes (i n)
               (assert
                (eql 42
                     (ecase mode
                       (:deep
                        (ecase path
                          (:empty (handle 42))
                          (:entry (handle 42 (ask (k) (resume k 0))))
                          (:resume (handle (perform 'ask) (ask (k) (resume k 42))))))
                       (:shallow
                        (ecase path
                          (:empty (handle-shallow 42))
                          (:entry (handle-shallow 42 (ask (k) (resume-with k 0))))
                          (:resume (handle-shallow (perform 'ask)
                                     (ask (k) (resume-with k 42))))))))))))
      (dolist (mode '(:shallow :deep))
        (dolist (path '(:empty :entry :resume))
          (batch mode path 8)
          (gc :gen 0)
          (let ((before (get-bytes-consed)) (n 8192))
            (batch mode path n)
            (assert (< (- (get-bytes-consed) before) (* n 8)))))))))

(with-test (:name :fixed-clause-table-allocation :skipped-on :interpreter)
  ;; No new table on entry, or when installing the next shallow table
  ;; before a tail redispatch. A heap handle or one cons would exceed
  ;; the allowance for allocation-region rounding.
  (locally (declare (optimize (speed 3) (debug 1)))
    (flet ((batch (mode n)
             (dotimes (i n)
               (assert
                (= 42 (ecase mode
                        (:deep
                         (handle (+ (perform 'ask) (perform 'emit 40))
                           (:ask (k) (resume k 0))
                           (ask (k) (resume k 2))
                           (emit (k x) (resume k x))))
                        (:shallow
                         (handle-shallow (+ (perform 'ask) (perform 'emit 40))
                           (:ask (k) (resume-with k 0))
                           (ask (k)
                             (resume-with k 2
                               (:ask (next) (resume-with next 0))
                               (emit (next x) (resume-with next x))))
                           (emit (k x) (resume-with k (- x)))))))))))
      (dolist (mode '(:shallow :deep))
        (batch mode 8)
        (gc :gen 0)
        (let ((before (get-bytes-consed)) (n 8192))
          (batch mode n)
          (assert (< (- (get-bytes-consed) before) (* n 8))))))))

(with-test (:name :shorter-clause-table)
  ;; The shorter replacement must forward the operation that was last
  ;; in the original table. Exercise the exceptional replacement path.
  (let ((problem (make-condition 'simple-error)))
    (assert
     (equal '(:caught :outer 42)
            (handle
                (handle-shallow
                    (list (handler-case (perform 'ask) (simple-error () :caught))
                          (perform 'pair 1 2) (perform 'emit 41))
                  (ask (k)
                    (discontinue-with k problem
                      (ask (next) (resume-with next :unexpected))
                      (emit (next x) (resume-with next (1+ x)))))
                  (:ask (k) (resume-with k :unexpected))
                  (pair (k a b) (resume-with k (+ a b))))
              (pair (k a b) (assert (= 3 (+ a b))) (resume k :outer)))))))

(with-test (:name :handler-return-allocation :skipped-on :interpreter)
  ;; Compare otherwise identical handler lifetimes with zero and many
  ;; values. Allow region rounding, but not even one cons per value.
  (locally (declare (optimize (speed 3) (debug 1)))
    (let ((n 2048))
      (labels ((measure (mode path results)
                 (gc :gen 0)
                 (let ((before (get-bytes-consed)))
                   (dotimes (i n)
                     (assert
                      (eql (eighth results)
                           (nth-value 7
                             (ecase mode
                               (:deep
                                (handle (if (eq path :body)
                                            (effect-test-values results)
                                            (perform 'ask))
                                  (ask (k) (declare (ignore k)) (effect-test-values results))))
                               (:shallow
                                (handle-shallow (if (eq path :body)
                                                    (effect-test-values results)
                                                    (perform 'ask))
                                  (ask (k) (declare (ignore k)) (effect-test-values results)))))))))
                   (- (get-bytes-consed) before))))
        (dolist (mode '(:shallow :deep))
          (dolist (path '(:body :clause))
            (let ((base (measure mode path nil))
                  (wide (measure mode path '(1 2 3 4 5 6 7 8))))
              (assert (< (- wide base) (* n 64))))))))))

(with-test (:name :deep-reinstatement)
  (let (seen)
    (assert (equal '(:a :a)
                   (handle (ask-twice)
                     (ask (k)
                       (push k seen)
                       (resume k :a)))))
    (assert (= (length seen) 2))
    (assert (not (eq (first seen) (second seen))))))

(with-test (:name :deep-resume-values)
  ;; Reinstatement includes all clauses. Each RESUME returns the values
  ;; of the computation or clause that completed under it.
  (assert (equal '(:outer :inner nil (10 20))
                 (multiple-value-list
                  (handle (values (multiple-value-list (perform 'ask))
                                  (multiple-value-list (perform 'pair 10 20)))
                    (ask (k) (multiple-value-call #'values :outer (resume k)))
                    (pair (k a b) (multiple-value-call #'values :inner (resume k a b)))))))
  (let ((count 0))
    (assert (equal '(1 (2 (1 2)))
                   (handle (ask-twice)
                     (ask (k)
                       (let ((n (incf count)))
                         (list n (resume k n)))))))))

(with-test (:name :shallow-replacement)
  (let ((seen nil))
    (assert
     (equal '(:a :b)
            (handle-shallow (ask-twice)
              (ask (k)
                (push :first seen)
                (resume-with k :a
                  (ask (next)
                    (push :second seen)
                    (assert (not (eq k next)))
                    (resume-with next :b)))))))
    (assert (equal seen '(:second :first)))))

(with-test (:name :shallow-empty-replacement)
  (assert (eq :unhandled
              (handler-case
                  (handle-shallow (ask-twice)
                    (ask (k) (resume-with k :a)))
                (sb-effects::unhandled-effect (c)
                  (assert (eq (sb-effects::effect-operation c) 'ask))
                  (assert (null (sb-effects::effect-arguments c)))
                  :unhandled))))
  (assert (equal '(:inner :outer)
                 (handle-shallow
                     (handle-shallow (ask-twice)
                       (ask (k) (resume-with k :inner)))
                   (ask (k) (resume-with k :outer))))))

(with-test (:name :shallow-replacement-does-not-merge)
  ;; The nonempty replacement omits ASK. The next ASK must pass through
  ;; it, but EMIT must still find the replacement when the outer K resumes.
  (assert (equal '(:first :outer (:new 42))
                 (handle-shallow
                     (handle-shallow
                         (list (perform 'ask) (perform 'ask) (perform 'emit 42))
                       (ask (k)
                         (resume-with k :first
                           (emit (next x) (resume-with next (list :new x)))))
                       (emit (k x) (resume-with k (list :old x))))
                   (ask (k) (resume-with k :outer))))))

(with-test (:name :handler-forwarding)
  ;; Forwarding ASK must preserve the skipped inner EMIT handler, even
  ;; when the accepting outer handler is replaced with an empty table.
  (macrolet ((check (outer resume-outer inner resume-inner)
               `(assert (equal '(:outer (:inner 17))
                               (,outer
                                   (,inner (list (perform 'ask) (perform 'emit 17))
                                     (emit (k x) (,resume-inner k (list :inner x))))
                                 (ask (k) (,resume-outer k :outer)))))))
    (check handle resume handle resume)
    (check handle resume handle-shallow resume-with)
    (check handle-shallow resume-with handle resume)
    (check handle-shallow resume-with handle-shallow resume-with)))

(with-test (:name :handler-clause-scope)
  ;; A clause itself runs outside the accepting boundary in either mode.
  (assert (eq :outer
              (handle-shallow
                  (handle-shallow (perform 'ask)
                    (ask (k) (resume-with k (perform 'ask))))
                (ask (outer) (resume-with outer :outer)))))
  (assert (equal '((:inner :outer) (:inner :outer))
                 (handle
                     (handle (ask-twice)
                       (ask (k) (resume k (list :inner (perform 'ask)))))
                   (ask (outer) (resume outer :outer))))))

(with-test (:name :mixed-nearest-handler)
  ;; The inner shallow handler wins once. The outer deep handler
  ;; handles both later requests after the empty replacement.
  (assert (equal '(:inner :outer :outer)
                 (handle
                     (handle-shallow (list (perform 'ask) (perform 'ask) (perform 'ask))
                       (ask (k) (resume-with k :inner)))
                   (ask (k) (resume k :outer)))))
  ;; Only the outer table changes. Both original requests reach the
  ;; deep handler, whose clause asks the current outer handler in turn.
  (assert (equal '((:inner :a) (:inner :b))
                 (handle-shallow
                     (handle (ask-twice)
                       (ask (k) (resume k (list :inner (perform 'ask)))))
                   (ask (outer)
                     (resume-with outer :a
                       (ask (next) (resume-with next :b))))))))

(with-test (:name :mixed-handler-around-resume)
  ;; The resumed computation keeps its deep ASK handler. Its first EMIT
  ;; reaches the new resumer, and the empty replacement lets the second
  ;; EMIT through to the original caller.
  (let ((calls 0))
    (assert
     (equal '(:first (:new 1) :second (:original 2))
            (handle
                (handle (list (perform 'ask) (perform 'emit 1)
                              (perform 'ask) (perform 'emit 2))
                  (ask (k)
                    (if (= (incf calls) 1)
                        (handle-shallow (resume k :first)
                          (emit (s x)
                            (gc :gen 0)
                            (resume-with s (list :new x))))
                        (resume k :second))))
              (emit (outer x) (resume outer (list :original x)))))))
  ;; Conversely, a deep handler around RESUME-WITH must remain active
  ;; across both operations, including the one after the replacement ASK.
  (assert
   (equal '(:first 10 :second 20)
          (handle-shallow (list (perform 'ask) (perform 'emit 1)
                                (perform 'ask) (perform 'emit 2))
            (ask (k)
              (handle (resume-with k :first
                        (ask (next) (resume-with next :second)))
                (emit (s x) (resume s (* 10 x)))))))))

(with-test (:name :mixed-abort-around-resume)
  (let (events)
    (assert (eq :aborted
                (handle
                    (unwind-protect
                         (progn (perform 'ask) (perform 'emit 1) (error "Resumed"))
                      (push :cleanup events))
                  (ask (k)
                    (prog1 (handle-shallow (resume k :start)
                             (emit (s x) (declare (ignore x)) (cancel s) :aborted))
                      (push :after-handler events))))))
    (assert (equal events '(:after-handler :cleanup)))))

(with-test (:name :shallow-operation-identity)
  (assert (equal '(:keyword :local)
                 (handle-shallow
                     (handle-shallow (list (perform :ask) (perform 'ask))
                       (ask (k) (resume-with k :local)))
                   (:ask (k) (resume-with k :keyword))))))

(with-test (:name :shallow-sibling-resumptions)
  ;; Two live children of the same parent need not finish in LIFO order.
  (assert (equal '((:first 1) (:second 2))
                 (handle-shallow (list :first (perform 'ask))
                   (ask (first)
                     (handle-shallow (list :second (perform 'ask))
                       (ask (second)
                         (list (resume-with first 1)
                               (progn (gc :gen 0) (resume-with second 2))))))))))

(with-test (:name :shallow-values)
  (let ((count 0))
    (assert (equal '(1 2)
                   (handle-shallow
                       (multiple-value-list
                        (perform 'pair (incf count) (incf count)))
                     (pair (k a b)
                       (resume-with k (progn (incf count) (values a b)))))))
    (assert (= count 3)))
  (assert (null (multiple-value-list
                 (handle-shallow (perform 'ask)
                   (ask (k) (resume-with k (values)))))))
  (assert (equal '(:clause 42)
                 (multiple-value-list
                  (handle-shallow (1+ (perform 'ask))
                    (ask (k) (values :clause (resume-with k 41)))))))
  (assert (equal '(1 2 3)
                 (multiple-value-list (handle-shallow (values 1 2 3))))))

(with-test (:name :shallow-validation)
  (assert (handler-case
              (progn (macroexpand-1 '(handle-shallow nil (ask (k)) (ask (k)))) nil)
            (error () t)))
  (assert (handler-case (progn (macroexpand-1 '(deffect bad (&rest x))) nil)
            (error () t)))
  (let ((started nil))
    (assert (handler-case
                (handle-shallow (setq started t)
                  (emit (k) (resume-with k nil)))
              (error () t)))
    (assert (not started)))
  (assert (eq :ok
              (handle-shallow
                  (progn (assert (handler-case (progn (perform 'ask 1) nil)
                                   (error () t)))
                         (perform 'ask))
                (ask (k)
                  ;; Invalid replacement clauses do not spend K.
                  (assert (handler-case
                              (progn (resume-with k nil (emit (next) (resume-with next nil)))
                                     nil)
                            (error () t)))
                  (resume-with k :ok))))))

(with-test (:name :shallow-unhandled-at-perform)
  (assert (equal '(emit (42))
                 (handle-shallow
                     (handler-case (perform 'emit 42)
                       (sb-effects::unhandled-effect (condition)
                         (list (sb-effects::effect-operation condition)
                               (sb-effects::effect-arguments condition))))
                   (ask (k) (resume-with k :unexpected))))))

(defvar *place* :outside)

(with-test (:name :tail-resumption-dynamic-scope)
  ;; The first resumer still owes a cleanup, a special unbinding and
  ;; postprocessing. Only subsequent tail calls can reuse the driver.
  (dolist (mode '(:deep :shallow))
    (let ((*place* :caller) (events nil) (count 0))
      (labels ((supply (k)
                 (if (eq mode :deep)
                     (resume k *place*)
                     (resume-with k *place* (ask (next) (clause next)))))
               (clause (k)
                 (if (= (incf count) 1)
                     (let ((*place* :resumer))
                       (unwind-protect (list :returned (supply k))
                         (push *place* events)))
                     (supply k)))
               (body ()
                 (unwind-protect
                      (progn
                        (dotimes (i 1000)
                          (assert (eq :resumer (perform 'ask)))
                          (assert (eq :resumer *place*)))
                        :done)
                   (push :child events))))
        (assert (equal '(:returned :done)
                       (if (eq mode :deep)
                           (handle (body) (ask (k) (clause k)))
                           (handle-shallow (body) (ask (k) (clause k)))))))
      (assert (= count 1000))
      (assert (eq *place* :caller))
      (assert (equal events '(:resumer :child))))))

(with-test (:name :shallow-gc-and-bindings)
  (let ((events nil))
    (assert
     (equal '(:first :second)
            (handle-shallow
                (let ((*place* :middle))
                  (let ((*place* :inside))
                    (unwind-protect (ask-twice)
                      (push *place* events))))
              (ask (k)
                (push *place* events)
                (gc :gen 0)
                (resume-with k :first
                  (ask (next)
                    (push *place* events)
                    (gc :full t)
                    (resume-with next :second)))))))
    (assert (equal events '(:inside :outside :outside)))))

(with-test (:name :shallow-abandonment)
  (let ((count 0))
    (assert (eq :aborted
                (handle-shallow
                    (unwind-protect (progn (perform 'ask) (error "Resumed"))
                      (incf count))
                  (ask (k) (cancel k) :aborted))))
    (assert (= count 1))
    (assert (eq :left
                (catch 'exit
                  (handle-shallow (unwind-protect (perform 'ask) (incf count))
                    (ask (k) (declare (ignore k)) (throw 'exit :left))))))
    (assert (= count 2))))

(with-test (:name :shallow-abandon-replacement)
  (release-leaked)
  (let (events saved)
    (assert (eq :aborted
                (handle-shallow (unwind-protect (ask-twice) (push :cleanup events))
                  (ask (k)
                    (prog1 (resume-with k :a
                             (ask (next) (setf saved next) :aborted))
                      (push :after-resume events))))))
    ;; Saving the handle keeps the computation. Abandon it explicitly.
    (assert (equal events '(:after-resume)))
    (assert (= 1 (sb-effects::parked-resumption-count)))
    (assert (eq :cancelled (cancel saved)))
    (assert (equal events '(:cleanup :after-resume)))
    (assert (eq :consumed
                (handler-case (resume-with saved :too-late)
                  (sb-effects::consumed-resumption () :consumed))))))

(sb-alien:define-alien-callable callback-ask sb-alien:int ()
  (handler-case (progn (perform 'ask) 0)
    (sb-effects::effect-barrier () 1)))

(with-test (:name :shallow-barriers)
  (assert
   (eq :ok
       (handle-shallow
           (progn
             (assert (eq :blocked
                         (handler-case (sb-sys:without-gcing (perform 'ask))
                           (sb-effects::effect-barrier () :blocked))))
             (let ((object (list :pin)))
               (assert (eq :blocked
                           (handler-case (sb-sys:with-pinned-objects (object)
                                           (perform 'ask))
                             (sb-effects::effect-barrier () :blocked)))))
             (handler-bind ((simple-condition
                              (lambda (c)
                                (declare (ignore c))
                                (assert (eq :blocked
                                            (handler-case (perform 'ask)
                                              (sb-effects::effect-barrier () :blocked)))))))
               (signal "Test condition dispatch"))
             (assert (= 1 (sb-alien:alien-funcall
                           (sb-alien:alien-callable-function 'callback-ask))))
             (perform 'ask))
         (ask (k)
           (assert (eq :blocked
                       (handler-case (sb-sys:without-gcing (resume-with k :forbidden))
                         (sb-effects::effect-barrier () :blocked))))
           (resume-with k :ok))))))

(define-condition injected-error (error) ())
(define-condition environment-probe (condition) ())

(defvar *inherited* :global)
(defvar *unbound-probe*)

(with-test (:name :effect-binding-restoration)
  (let ((*place* :caller) (*unbound-probe* :caller) (*inherited* :caller) events)
    (assert
     (equal '(:assigned :bound :resumer)
            (handle
                (let ((*place* :middle))
                  (unwind-protect
                       (handle-shallow
                           (progv '(*place* *unbound-probe*) '(:inner)
                             (assert (not (boundp '*unbound-probe*)))
                             (setf *place* :assigned)
                             (unwind-protect
                                  (progn
                                    (perform 'ask)
                                    (assert (not (boundp '*unbound-probe*)))
                                    (setf *unbound-probe* :bound)
                                    (prog1 (list *place* *unbound-probe* *inherited*)
                                      (setf *inherited* :changed)))
                               (push *place* events))))
                    (push *place* events)))
              (ask (k)
                (assert (null events))
                (assert (eq *unbound-probe* :caller))
                (assert (eq *place* :caller))
                (let ((*place* :resumer) (*inherited* :resumer))
                  (gc :gen 0)
                  (prog1 (resume k nil)
                    (assert (eq *place* :resumer))
                    (assert (eq *inherited* :changed))))))))
    (assert (equal '(:middle :assigned) events))
    (assert (eq *place* :caller))
    (assert (eq *unbound-probe* :caller))
    (assert (eq *inherited* :caller))))

(with-test (:name :effect-attached-environment)
  (let (events saved)
    (flet ((note (who) (lambda (c) (declare (ignore c)) (push who events))))
      (handler-bind ((environment-probe (note :original)))
        (restart-bind ((lookup (lambda () :original)))
          (handle
              (handler-bind ((environment-probe (note :child)))
                (restart-bind ((local-restart (lambda () :child)))
                  (setf saved (find-restart 'local-restart))
                  (assert (eq :original (invoke-restart 'lookup)))
                  (signal 'environment-probe)
                  (perform 'ask)
                  (assert (eq saved (find-restart 'local-restart)))
                  (assert (member saved (compute-restarts)))
                  (assert (eq :child (invoke-restart saved)))
                  (assert (eq :resumer (invoke-restart 'lookup)))
                  (signal 'environment-probe)))
            (ask (k)
              (signal 'environment-probe)
              (assert (not (find-restart saved)))
              (assert (not (member saved (compute-restarts))))
              (assert (handler-case (progn (invoke-restart saved) nil)
                        (control-error () t)))
              (handler-bind ((environment-probe (note :resumer)))
                (restart-bind ((lookup (lambda () :resumer)))
                  (resume k nil)))))
          (assert (eq :original (invoke-restart 'lookup)))
          (assert (not (find-restart 'local-restart))))))
    (assert (equal (reverse events)
                   '(:child :original :original :child :resumer :original)))))

(with-test (:name :effect-cancel-through-progv)
  ;; PROGV restores a saved binding pointer. Its internal cleanup must
  ;; not remove a guard binding that the compiler will try to pop again.
  (let ((*place* :caller) (*unbound-probe* :caller) events)
    (assert
     (eq :cancelled
         (handle
             (let ((*place* :outer))
               (unwind-protect
                    (progv '(*place* *unbound-probe*) '(:inner)
                      (unwind-protect (perform 'ask)
                        (assert (not (boundp '*unbound-probe*)))
                        (push *place* events)))
                 (push *place* events)))
           (ask (k) (cancel k)))))
    (assert (equal '(:outer :inner) events))
    (assert (eq *place* :caller))
    (assert (eq *unbound-probe* :caller))))

(with-test (:name :effect-parent-handler-masking)
  (let (calls)
    (handler-bind ((environment-probe (lambda (c) (declare (ignore c)) (push :outer calls))))
      (handle
          (handler-bind ((environment-probe
                           (lambda (c)
                             (push :middle calls)
                             (when (cdr calls) (error "Recursive handler"))
                             (signal c))))
            (handle-shallow (signal 'environment-probe)))))
    (assert (equal '(:outer :outer :middle) calls))))

(with-test (:name :effect-condition-binding-depth :skipped-on :interpreter)
  ;; Measure inside the first local cluster, before a nonlocal exit can
  ;; unwind the bindings. Allow one mask and one capture barrier.
  (let ((condition (make-condition 'environment-probe)) start depth)
    (handler-bind ((environment-probe
                     (lambda (c)
                       (declare (ignore c))
                       (setf depth (- (sb-sys:sap-int (sb-kernel:binding-stack-pointer-sap))
                                      start)))))
      (setf start (sb-sys:sap-int (sb-kernel:binding-stack-pointer-sap)))
      (signal condition)
      (assert (= start (sb-sys:sap-int (sb-kernel:binding-stack-pointer-sap)))))
    (assert (<= 0 depth (* 2 sb-vm:binding-size sb-vm:n-word-bytes)))))

;; A SATISFIES test is user code, just like a HANDLER-BIND function.
;; It runs with its entire cluster masked and may itself signal.
(defun dispatch-predicate (condition)
  (and (typep condition 'environment-probe)
       (handler-case (progn (perform 'ask) nil)
         (sb-effects::effect-barrier () t))))

(with-test (:name :effect-condition-predicate-and-case-body)
  (let ((condition (make-condition 'environment-probe)) (calls 0))
    (assert (equal '(:resumed 42)
                   (multiple-value-list
                    (handle
                        (handler-case (signal condition)
                          ((satisfies dispatch-predicate) (c)
                            (assert (eq c condition))
                            ;; The clause body is outside dispatch.
                            (perform 'ask)))
                      (ask (k) (incf calls) (resume k :resumed 42))))))
    (assert (= calls 1))))

(with-test (:name :effect-parent-handler-local-exits)
  ;; The parent handler runs on the child stack. Neither a nested
  ;; HANDLER-CASE nor a local RESTART-CASE should relay its exit to the
  ;; parent. A returning RESTART-BIND must still forbid capture.
  (let ((events nil) (condition (make-condition 'environment-probe)))
    (handler-bind
        ((environment-probe
           (lambda (c)
             (assert (eq c condition))
             (handler-case (signal c)
               (environment-probe (again)
                 (assert (eq again c))
                 (push :caught events)))
             (restart-case (invoke-restart 'local-exit 42)
               (local-exit (n) (push n events)))
             (restart-bind
                 ((local-call
                    (lambda ()
                      (handler-case (perform 'ask)
                        (sb-effects::effect-barrier () (push :blocked events))))))
               (invoke-restart 'local-call)))))
      (assert (eq :done
                  (handle-shallow
                      (progn (signal condition) (perform 'ask))
                    (ask (k) (push :resumed events) (resume-with k :done))))))
    (assert (equal events '(:resumed :blocked 42 :caught)))))

(with-test (:name :effect-restart-association)
  (let ((condition (make-condition 'environment-probe)))
    (restart-bind ((outer (lambda () :outer)))
      (handle
          (restart-bind ((local-restart (lambda () :local)))
            (with-condition-restarts condition (list (find-restart 'outer))
              (assert (eq :blocked
                          (handler-case (perform 'ask)
                            (sb-effects::effect-barrier () :blocked)))))
            (with-condition-restarts condition (list (find-restart 'local-restart))
              (perform 'ask)
              (assert (find-restart 'local-restart condition))
              (assert (not (find-restart 'local-restart (make-condition 'environment-probe))))))
        (ask (k)
          (assert (not (find-restart 'local-restart condition)))
          (assert (find-restart 'outer (make-condition 'environment-probe)))
          (resume k nil))))))

(with-test (:name :effect-discontinue-at-perform)
  (let ((problem (make-condition 'injected-error)) (calls 0) events)
    (assert
     (equal '(:recovered :again)
            (handle
                (handle-shallow
                    (let ((*place* :child))
                      (unwind-protect
                           (list (handler-case (perform 'ask)
                                   (injected-error (c)
                                     (assert (eq c problem))
                                     (push *place* events)
                                     :recovered))
                                 (perform 'ask))
                        (push :cleanup events))))
              (ask (k)
                (if (= 1 (incf calls))
                    (discontinue k problem)
                    (resume k :again))))))
    (assert (= calls 2))
    (assert (equal '(:cleanup :child) events))))

(with-test (:name :effect-discontinue-with)
  (let ((calls 0))
    (assert
     (equal '(:local :replacement)
            (handle-shallow
                (list (restart-case (perform 'ask)
                        (recover () :local))
                      (perform 'ask))
              (ask (k)
                (handler-bind ((injected-error
                                 (lambda (c)
                                   (declare (ignore c))
                                   (invoke-restart 'recover))))
                  (discontinue-with k (progn (incf calls) (make-condition 'injected-error))
                    (ask (next) (resume-with next :replacement))))))))
    (assert (= calls 1))))

(with-test (:name :effect-cleanups-on-every-exit)
  ;; Compile both the protected code and the driver with each policy.
  ;; The inner handler forwards ASK, so the two cleanups are on distinct
  ;; stacks. Collect again while an exit and its values are in flight.
  (dolist (policy '(((speed 3) (debug 0) (safety 1))
                    ((speed 0) (debug 3) (safety 3))))
    (let ((run
            (compile
             nil
             `(lambda (action)
                (declare (optimize ,@policy))
                (let (events (problem (make-condition 'injected-error)))
                  (let ((answer
                          (multiple-value-list
                           (handler-case
                               (handle
                                   (let ((*place* :outer))
                                     (unwind-protect
                                          (handle-shallow
                                              (let ((*place* :inner))
                                                (unwind-protect
                                                     (multiple-value-prog1 (perform 'ask)
                                                       (push :returned events))
                                                  (gc :gen 0)
                                                  (push *place* events))))
                                       (gc :full t)
                                       (push *place* events)))
                                 (ask (k)
                                   (assert (null events))
                                   (ecase action
                                     (:resume (resume k :a :b :c :d :e :f))
                                     (:discontinue (discontinue k problem))
                                     (:cancel (cancel k))
                                     (:abandon (values :clause :result))
                                     (:fail (error problem)))))
                             (injected-error (condition)
                               (assert (eq condition problem))
                               (push :caught events)
                               :failed)))))
                    (list answer (reverse events))))))))
      (assert (equal '((:a :b :c :d :e :f) (:returned :inner :outer)) (funcall run :resume)))
      (assert (equal '((:failed) (:inner :outer :caught)) (funcall run :discontinue)))
      (assert (equal '((:cancelled) (:inner :outer)) (funcall run :cancel)))
      (assert (equal '((:clause :result) (:inner :outer)) (funcall run :abandon)))
      (assert (equal '((:failed) (:inner :outer :caught)) (funcall run :fail))))))

(with-test (:name :effect-cancel-bypasses-handlers)
  (let (events)
    (assert
     (eq :cancelled
         (handle-shallow
             (let ((*place* :child))
               (handler-bind ((condition (lambda (c) (push c events))))
                 (unwind-protect
                      (progn (perform 'ask) (push :continued events))
                   (push *place* events))))
           (ask (k)
             (assert (null events))
             (prog1 (cancel k)
               (assert (equal events '(:child))))))))
    (assert (equal events '(:child)))))

(with-test (:name :effect-cleanup-replaces-exit)
  ;; A local exit in the cleanup supersedes the private cancellation.
  (let ((count 0))
    (assert (equal '(:replacement 42)
                   (multiple-value-list
                    (handle
                        (block done
                          (unwind-protect (perform 'ask)
                            (incf count)
                            (return-from done (values :replacement 42))))
                      (ask (k) (cancel k))))))
    (assert (= count 1)))
  ;; A cleanup error must replace cancellation, even if the receiving
  ;; HANDLER-CASE is on another stack.
  (let ((problem (make-condition 'injected-error)) events)
    (assert (eq problem
                (handler-case
                    (handle
                        (unwind-protect
                             (unwind-protect (perform 'ask)
                               (push :inner events)
                               (error problem))
                          (push :outer events))
                      (ask (k) (cancel k)))
                  (injected-error (c) c))))
    (assert (equal '(:outer :inner) events))))

(with-test (:name :effect-reject-capture-during-unwind)
  (let (events)
    (assert
     (eq :cancelled
         (handle
             (unwind-protect (perform 'ask)
               (handler-case (perform 'ask)
                 (sb-effects::effect-barrier () (push :blocked events))))
           (ask (k) (push :clause events) (cancel k)))))
    (assert (equal '(:blocked :clause) events)))
  ;; An ordinary THROW also leaves a destination and values in flight.
  ;; This path does not set the boundary's cancellation flag.
  (let ((tag (gensym)) (count 0))
    (assert (equal '(:left 42)
                   (multiple-value-list
                    (handle
                        (catch tag
                          (unwind-protect (throw tag (values :left 42))
                            (handler-case (perform 'ask)
                              (sb-effects::effect-barrier () (incf count)))))
                      (ask (k) (declare (ignore k)) (error "Captured during THROW"))))))
    (assert (= count 1))))

(with-test (:name :effect-parent-case-exit)
  ;; A parent restart's GO must run on its owning stack after the inner
  ;; stacks have finished unwinding, even if a cleanup collects.
  (let (events)
    (assert (equal '(:a 42)
                   (multiple-value-list
                    (restart-case
                        (handle
                            (unwind-protect
                                 (handle-shallow
                                     (unwind-protect
                                          (invoke-restart 'escape :a 42)
                                       (push :inner events)
                                       (gc :gen 0)))
                              (push :outer events)))
                      (escape (a b)
                        (push :escaped events)
                        (values a b))))))
    (assert (equal '(:escaped :outer :inner) events))))

;; Keep the capturing frame out of the resumer, even at high speed.
(defvar *park-events* nil)
(declaim (notinline park-ask park-shallow reuse-caller-stack))

(defun park-ask ()
  (handle
      (let ((*place* :child))
        (unwind-protect
             (let ((x (perform 'ask)))
               (list (1+ x) *place*))
          (push *place* *park-events*)))
    (ask (k) k)))

(defun park-shallow ()
  (handle-shallow (list (perform 'ask) (perform 'ask))
    (ask (k) k)))

(declaim (notinline park-for-allocation))
(defun park-for-allocation (mode)
  (ecase mode
    (:deep (handle (perform 'ask) (ask (k) k)))
    (:shallow (handle-shallow (perform 'ask) (ask (k) k)))))

(defun resumption-size ()
  (sb-vm::primitive-object-size
   (sb-effects::make-resumption sb-thread:*current-thread* 'ask 0)))

(with-test (:name :cold-delayed-resumption-allocation :skipped-on :interpreter)
  (release-leaked)
  ;; Each worker starts with neither a spare stack nor a previous handler.
  ;; A single batch fits in an open allocation region. Check its free
  ;; pointer directly since GET-BYTES-CONSED can miss the whole batch.
  ;; Each handoff allocates its handle and nothing else.
  (dolist (mode '(:deep :shallow))
    (assert
     (sb-thread:join-thread
      (sb-thread:make-thread
       (lambda ()
         (let ((handles (make-array 32))
               (size (resumption-size)))
           (gc :gen 0)
           ;; Open the region that handles are allocated in.
           (setf (svref handles 0)
                 (sb-effects::make-resumption sb-thread:*current-thread* 'ask 0))
           (flet ((free-pointer (slot)
                    (sb-sys:sap-int (sb-vm::current-thread-offset-sap slot))))
             (let ((cons (free-pointer sb-vm::thread-cons-tlab-slot))
                   (boxed (free-pointer sb-vm::thread-boxed-tlab-slot))
                   (mixed (free-pointer sb-vm::thread-mixed-tlab-slot))
                   (epoch sb-kernel::*gc-epoch*))
               (dotimes (i (length handles))
                 (setf (svref handles i) (park-for-allocation mode)))
               (loop for i downfrom (1- (length handles)) to 0 for k = (svref handles i) do
                 (if (oddp i)
                     (assert (eq :cancelled (cancel k)))
                     (assert (= i (if (eq mode :deep) (resume k i) (resume-with k i))))))
               (and (eq epoch sb-kernel::*gc-epoch*)
                    (= cons (free-pointer sb-vm::thread-cons-tlab-slot))
                    (= (* size (length handles))
                       (+ (- (free-pointer sb-vm::thread-boxed-tlab-slot) boxed)
                          (- (free-pointer sb-vm::thread-mixed-tlab-slot) mixed)))
                    (zerop (sb-effects::parked-resumption-count))))))))))))

(with-test (:name :delayed-resumption-allocation :skipped-on :interpreter)
  (release-leaked)
  ;; Keep eight handlers live, then finish them oldest first. Each
  ;; capture allocates its handle and nothing else. Account for region
  ;; rounding, but do not allow even one cons more.
  (let ((handles (make-array 8)))
    (flet ((batch (mode n)
             (dotimes (i n)
               (dotimes (j 8)
                 (setf (svref handles j) (park-for-allocation mode)))
               (dotimes (j 8)
                 (let ((k (shiftf (svref handles j) nil)))
                   (if (oddp j)
                       (assert (eq :cancelled (cancel k)))
                       (assert (= j (if (eq mode :deep)
                                        (resume k j)
                                        (resume-with k j))))))))))
      (dolist (mode '(:deep :shallow))
        (batch mode 2)
        (gc :gen 0)
        (let ((before (get-bytes-consed)))
          (batch mode 1024)
          (assert (< (- (get-bytes-consed) before)
                     (* 8192 (+ 8 (resumption-size))))))
        (assert (zerop (sb-effects::parked-resumption-count)))))))

(with-test (:name :delayed-nested-case-exit)
  (release-leaked)
  ;; The original driver has gone away. Relay a case exit to a new
  ;; enclosing segment, collecting in both intermediate cleanups.
  (let* ((*park-events* nil)
         (k (handle
                (unwind-protect
                     (progn
                       (perform 'ask)
                       (handle-shallow
                           (unwind-protect (invoke-restart 'escape 42)
                             (push :inner *park-events*)
                             (gc :gen 0))))
                  (push :outer *park-events*)
                  (gc :full t))
              (ask (k) k))))
    (gc :full t)
    (assert (= 42 (handle-shallow
                      (restart-case (resume k nil)
                        (escape (value)
                          (push :escaped *park-events*)
                          value)))))
    (assert (equal '(:escaped :outer :inner) *park-events*))
    (let ((fresh (park-for-allocation :shallow)))
      (assert (handler-case (progn (resume k nil) nil)
                (sb-effects::consumed-resumption () t)))
      (assert (handler-case (progn (cancel k) nil)
                (sb-effects::consumed-resumption () t)))
      (assert (eq :fresh (resume-with fresh :fresh))))
    (assert (equal '(:escaped :outer :inner) *park-events*))
    (assert (zerop (sb-effects::parked-resumption-count)))))

(with-test (:name :delayed-reentrant-claim)
  (release-leaked)
  ;; The resumed child sees its own handle as data before the native
  ;; attachment returns. It must already be spent.
  (dolist (mode '(:deep :shallow))
    (let ((k (ecase mode
               (:deep
                (handle (let ((self (perform 'ask)))
                          (handler-case (cancel self)
                            (sb-effects::consumed-resumption () :spent)))
                  (ask (k) k)))
               (:shallow
                (handle-shallow (let ((self (perform 'ask)))
                                  (handler-case (resume-with self nil)
                                    (sb-effects::consumed-resumption () :spent)))
                  (ask (k) k))))))
      (assert (eq :spent (if (eq mode :deep) (resume k k) (resume-with k k))))
      (assert (handler-case (progn (cancel k) nil)
                (sb-effects::consumed-resumption () t)))
      (assert (zerop (sb-effects::parked-resumption-count))))))

(with-test (:name :delayed-attachment-consumes-sibling)
  (release-leaked)
  ;; While the older attachment runs, remove its predecessor from the
  ;; registry. Completion must unlink from the updated list.
  (let* ((last (park-for-allocation :shallow))
         (middle (handle (let ((other (perform 'ask)))
                           (prog1 (cancel other) (gc :gen 0)))
                   (ask (k) k)))
         (first (park-for-allocation :deep)))
    (assert (eq :cancelled (resume middle first)))
    (assert (= 1 (sb-effects::parked-resumption-count)))
    (dolist (spent (list first middle))
      (assert (handler-case (progn (resume spent 1) nil)
                (sb-effects::consumed-resumption () t))))
    (assert (eq :live (resume-with last :live)))
    (assert (zerop (sb-effects::parked-resumption-count)))))

(with-test (:name :effect-root-dispatch-blocks-delayed-resumption)
  ;; No effect handler is active at SIGNAL entry. A parked computation
  ;; must not resume or be consumed until dispatch has finished.
  (let* ((*park-events* nil) (k (park-ask)) (blocked nil))
    (handler-bind ((environment-probe
                     (lambda (c)
                       (declare (ignore c))
                       (handler-case (resume k 0)
                         (sb-effects::effect-barrier () (setq blocked t))))))
      (assert (null (signal 'environment-probe))))
    (assert blocked)
    (assert (null *park-events*))
    (assert (equal '(42 :child) (resume k 41)))
    (assert (equal '(:child) *park-events*))))

(with-test (:name :tail-call-to-different-resumption)
  (release-leaked)
  ;; Tail position alone is insufficient. The inner clause is abandoning
  ;; its own continuation and resuming a different, parked computation.
  (let* ((*park-events* nil)
         (parked (park-ask)))
    (assert (equal '(42 :child)
                   (handle (unwind-protect (perform 'ask) (push :abandoned *park-events*))
                     (ask (k) (declare (ignore k)) (resume parked 41)))))
    ;; The ignored computation is left suspended. Compiled code can
    ;; prove here that nothing else holds it, and releases it at once.
    (assert (equal *park-events*
                   (if (eq sb-ext:*evaluator-mode* :compile)
                       '(:abandoned :child)
                       '(:child))))
    (release-leaked)
    (assert (equal *park-events* '(:abandoned :child)))
    (assert (zerop (sb-effects::parked-resumption-count)))))

(with-test (:name :tail-resumption-exits)
  (dolist (mode '(:shallow :deep))
    (dolist (exit '(:cancel :fail :decline))
      (let ((calls 0) (cleanups 0) first last)
        (labels ((clause (k)
                   (unless first (setf first k))
                   (setf last k)
                   (cond ((= 128 (incf calls))
                          (ecase exit
                            (:cancel (cancel k))
                            (:fail (error 'injected-error))
                            (:decline (values :declined :redispatch))))
                         ((eq mode :deep) (resume k nil))
                         (t (resume-with k nil (ask (next) (clause next))))))
                 (body ()
                   (unwind-protect
                        (progn (dotimes (i 128) (perform 'ask)) (error "Resumed past exit"))
                     (incf cleanups))))
          (assert (equal (ecase exit
                           (:cancel '(:cancelled)) (:fail '(:failed))
                           (:decline '(:declined :redispatch)))
                         (multiple-value-list
                          (handler-case
                              (if (eq mode :deep)
                                  (handle (body) (ask (k) (clause k)))
                                  (handle-shallow (body) (ask (k) (clause k))))
                            (injected-error () :failed))))))
        (assert (= 128 calls))
        ;; This clause stores its handle, so declining leaves it live.
        (when (eq exit :decline)
          (assert (zerop cleanups))
          (assert (eq :cancelled (cancel last))))
        (assert (= 1 cleanups))
        (assert (handler-case (progn (cancel first) nil)
                  (sb-effects::consumed-resumption () t)))
        (assert (null sb-effects::*resumptions*))))))

(defun reuse-caller-stack (n)
  (let ((data (list n n n n n n n n)))
    (declare (dynamic-extent data))
    (when (plusp n) (reuse-caller-stack (1- n)))
    (assert (= n (car (last data))))))

(with-test (:name :delayed-resume-and-cancel)
  (flet ((exercise (finish)
           (let* ((*park-events* nil)
                  (k (park-ask)))
             (assert (null *park-events*))
             (reuse-caller-stack 128)
             (gc :gen 0)
             (sb-thread:join-thread (sb-thread:make-thread (lambda () (gc :full t))))
             (let ((*place* :caller))
               (list (funcall finish k) *place* *park-events*)))))
    (assert (equal '((42 :child) :caller (:child))
                   (exercise (lambda (k) (resume k 41)))))
    (assert (equal '(:cancelled :caller (:child)) (exercise #'cancel)))))

(with-test (:name :park-from-active-clause)
  (release-leaked)
  ;; The new handle outlives both its own temporary lookup entry and
  ;; the enclosing clause's entry. Neither can back the parked registry.
  (let (outer parked)
    (assert (eq :done
                (handle (perform 'ask)
                  (ask (k)
                    (setf outer k parked (park-shallow))
                    (resume k :done)))))
    (assert (null sb-effects::*resumptions*))
    (let ((entry sb-effects::*parked-resumptions*))
      (assert (= 1 (sb-effects::parked-resumption-count)))
      (assert (and entry (not (stack-allocated-p entry)))))
    (reuse-caller-stack 128)
    (gc :full t)
    (assert (handler-case (progn (cancel outer) nil)
              (sb-effects::consumed-resumption () t)))
    (assert (equal '(1 2)
                   (resume-with parked 1
                     (ask (next)
                       (assert (handler-case (progn (cancel parked) nil)
                                 (sb-effects::consumed-resumption () t)))
                       (resume-with next 2)))))
    (assert (zerop (sb-effects::parked-resumption-count)))))

(with-test (:name :delayed-interleaved-handlers)
  (release-leaked)
  (let* ((*park-events* nil)
         (first (park-shallow))
         (second (park-ask))
         (third (park-shallow)))
    (assert (= 3 (sb-effects::parked-resumption-count)))
    (reuse-caller-stack 64)
    (assert (equal '((42 :child) (:a :b) (:a :outer))
                   (mapcar #'funcall
                           (list (lambda () (resume second 41))
                                 (lambda ()
                                   (gc :gen 0)
                                   (resume-with first :a (ask (k) (resume-with k :b))))
                                 (lambda ()
                                   (handle (resume-with third :a)
                                     (ask (k) (resume k :outer))))))))
    (assert (equal *park-events* '(:child)))
    (assert (zerop (sb-effects::parked-resumption-count)))))

(with-test (:name :delayed-current-environment)
  (let ((events nil)
        (k (restart-bind ((lookup (lambda () :expired)))
             (handle (progn (perform 'ask)
                            (signal 'environment-probe)
                            (list *place* (invoke-restart 'lookup)))
               (ask (k) k)))))
    (reuse-caller-stack 64)
    (let ((*place* :current))
      (handler-bind ((environment-probe (lambda (c) (declare (ignore c)) (push :new events))))
        (restart-bind ((lookup (lambda () :new)))
          (assert (equal '(:current :new) (resume k nil))))))
    (assert (equal events '(:new))))
  (let ((*park-events* nil) (k (park-ask)) (problem (make-condition 'injected-error)))
    (assert (eq problem (handler-case (discontinue k problem) (injected-error (c) c))))
    (assert (equal *park-events* '(:child)))))

(declaim (notinline park-deep-pair park-shallow-cleanup))
(defun park-deep-pair ()
  (handle (list (perform 'emit :first) (perform 'emit :second))
    (emit (k value)
      (ecase value
        (:first k)
        (:second (resume k :reinstalled))))))

(defun park-shallow-cleanup ()
  (handle-shallow
      (let ((*place* :shallow))
        (unwind-protect (perform 'ask)
          (push *place* *park-events*)))
    (ask (k) k)))

(with-test (:name :delayed-handler-modes)
  (release-leaked)
  (let* ((*park-events* nil)
         (cancelled (park-shallow-cleanup))
         (deep (park-deep-pair))
         (failed (park-shallow-cleanup))
         (problem (make-condition 'injected-error)))
    (reuse-caller-stack 128)
    (gc :gen 0)
    (assert (null *park-events*))
    (assert (equal '(:late :reinstalled) (resume deep :late)))
    (assert (eq :cancelled (cancel cancelled)))
    (assert (equal '(:shallow) *park-events*))
    (assert (eq problem (handler-case (discontinue-with failed problem)
                          (injected-error (c) c))))
    (dolist (spent (list deep cancelled failed))
      (assert (handler-case (progn (cancel spent) nil)
                (sb-effects::consumed-resumption () t))))
    (assert (equal '(:shallow :shallow) *park-events*))
    (assert (zerop (sb-effects::parked-resumption-count)))))

(defmacro check-unsafe-escape (form)
  `(progn
     (assert (handler-case (progn ,form nil)
               (sb-effects::unsafe-resumption-escape () t)))
     (assert (zerop (sb-effects::parked-resumption-count)))))

;;; Nothing restricts the shape of a computation that outlives its
;;; handler. It can close over variables, perform from any depth and
;;; exit to a block that is still live when it runs again.
(defun yield-tree (tree)
  (cond ((consp tree) (yield-tree (car tree)) (yield-tree (cdr tree)))
        (tree (perform 'emit tree))))

(with-test (:name :delayed-open-computation)
  (release-leaked)
  (let* ((count 0)
         (k (handle (progn (incf count (perform 'ask)) (incf count (perform 'ask)) count)
              (ask (k) k))))
    (assert (zerop count))
    (setf k (resume k 1))
    (assert (= count 1))
    (assert (= 3 (resume k 2)))
    (assert (= count 3)))
  (multiple-value-bind (item k)
      (handle (progn (yield-tree '((1 2) (3 (4 5)) 6)) (values nil nil))
        (emit (k item) (values item k)))
    (assert (equal '(1 2 3 4 5 6)
                   (loop while k collect item
                         do (multiple-value-setq (item k) (resume k nil))))))
  (let ((k (block outside
             (handle (progn (perform 'ask) (return-from outside :exited))
               (ask (k) k)))))
    ;; That block has returned.
    (assert (handler-case (progn (resume k nil) nil)
              (control-error () t))))
  (assert (eq :exited
              (block outside
                (let ((k (handle (progn (perform 'ask) (return-from outside :exited))
                           (ask (k) k))))
                  (resume k nil)
                  :unreached))))
  (assert (zerop (sb-effects::parked-resumption-count))))

(with-test (:name :delayed-scope-limits)
  (release-leaked)
  ;; A handler installed inside another computation can outlive both.
  (let* ((*park-events* nil)
         (k (handle (park-ask) (ask (k) (resume k :wrong)))))
    (assert (= 1 (sb-effects::parked-resumption-count)))
    (assert (equal '(2 :child) (resume k 1)))
    (assert (equal '(:child) *park-events*)))
  ;; A replacement handler can park the computation again.
  (let* ((first (park-shallow))
         (second (resume-with first :a (ask (k) k))))
    (assert (handler-case (progn (cancel first) nil)
              (sb-effects::consumed-resumption () t)))
    (assert (= 1 (sb-effects::parked-resumption-count)))
    (assert (equal '(:a :b) (resume-with second :b)))
    (assert (zerop (sb-effects::parked-resumption-count))))
  (let ((*park-events* nil)
        (pin (opaque-identity (list :pin))))
    (sb-sys:with-pinned-objects (pin)
      (check-unsafe-escape (park-ask)))
    (assert (equal '(:child) *park-events*))))

(defvar *callback-resumption*)
(sb-alien:define-alien-callable callback-resume sb-alien:int ()
  (handler-case (progn (cancel *callback-resumption*) 0)
    (sb-effects::effect-barrier () 1)))

(with-test (:name :delayed-transfer-barriers)
  (let ((*park-events* nil))
    (sb-sys:without-interrupts (check-unsafe-escape (park-ask)))
    (assert (equal *park-events* '(:child))))
  (let* ((*park-events* nil)
         (*callback-resumption* (park-ask)))
    (assert (= 1 (sb-alien:alien-funcall
                  (sb-alien:alien-callable-function 'callback-resume))))
    (assert (handler-case (progn (sb-sys:without-interrupts
                                  (cancel *callback-resumption*)) nil)
              (sb-effects::effect-barrier () t)))
    #+arena-allocator
    (let ((arena (sb-vm::new-arena 1048576)))
      (unwind-protect
           (sb-vm:with-arena (arena)
             (assert (handler-case (progn (resume *callback-resumption* 1) nil)
                       (sb-effects::effect-barrier () t)))
             (assert (handler-case (progn (park-ask) nil)
                       (sb-effects::effect-barrier () t))))
        (sb-vm::destroy-arena arena)))
    (assert (null *park-events*))
    (assert (equal '(42 :child) (resume *callback-resumption* 41)))
    (assert (equal '(:child) *park-events*))))

;;; Where a computation cannot outlive its handler, a clause that returns
;;; without using its handle is refused wherever the handle went. The
;;; computation is unwound first and the handle is consumed.
(defvar *escape-queue* nil)
(defun escape-ask (how)
  (handle (unwind-protect (perform 'ask) (push :child *park-events*))
    (ask (k) (ecase how
               (:direct k)
               (:second (values :parked k))
               (:wrap (list k))
               (:store (push k *escape-queue*) nil)
               (:ignore nil)
               (:resume (resume k 1))
               (:cancel (cancel k))))))
(with-test (:name :unsafe-escape-of-indirect-handle)
  (dolist (how '(:direct :second :wrap :store :ignore))
    (let ((*park-events* nil) (*escape-queue* nil))
      (sb-sys:without-interrupts (check-unsafe-escape (escape-ask how)))
      (assert (equal *park-events* '(:child)))
      (when (eq how :store)
        (let ((k (first *escape-queue*)))
          (assert (eq :consumed (sb-effects:resumption-state k)))
          (assert (handler-case (progn (resume k 1) nil)
                    (sb-effects::consumed-resumption () t)))))))
  ;; A clause that uses its handle is unaffected.
  (let ((*park-events* nil))
    (assert (eql 1 (sb-sys:without-interrupts (escape-ask :resume))))
    (assert (eq :cancelled (sb-sys:without-interrupts (escape-ask :cancel))))
    (assert (equal *park-events* '(:child :child))))
  ;; With interrupts enabled every shape suspends and can be resumed.
  (dolist (how '(:direct :second :wrap :store :ignore))
    (let* ((*park-events* nil) (*escape-queue* nil)
           (values (multiple-value-list (escape-ask how)))
           (k (ecase how
                (:direct (first values))
                (:second (second values))
                (:wrap (first (first values)))
                (:store (first *escape-queue*))
                (:ignore (first (sb-effects:list-resumptions))))))
      (assert (eq :suspended (sb-effects:resumption-state k)))
      (assert (eql 1 (resume k 1)))
      (assert (equal *park-events* '(:child)))
      (assert (zerop (sb-effects::parked-resumption-count))))))

;;; A handle that compiled code provably keeps to itself is released
;;; when the clause returns, here as anywhere else.
(with-test (:name :unsafe-escape-not-signalled-for-private-handle
            :skipped-on :interpreter)
  (let ((*park-events* nil))
    (assert (eq :left
                (sb-sys:without-interrupts
                  (handle (unwind-protect (perform 'ask)
                            (push :child *park-events*))
                    (ask (k) (declare (ignore k)) :left)))))
    (assert (equal *park-events* '(:child)))
    (assert (zerop (sb-effects::parked-resumption-count)))))

(with-test (:name :interrupted-effect-stack)
  ;; Deliver a real thread interruption while the child is active. An
  ;; interrupt handler can enable interrupts itself, but it cannot yield
  ;; its signal frame or consume a previously parked computation.
  (let ((k (park-shallow))
        (thread sb-thread:*current-thread*)
        (done (sb-thread:make-semaphore))
        (result nil))
    (assert
     (eq :after
         (handle
             (progn
               (sb-thread:join-thread
                (sb-thread:make-thread
                 (lambda ()
                   (sb-thread:interrupt-thread
                    thread
                    (lambda ()
                      (sb-sys:with-interrupts
                        (setf result
                              (and (handler-case (progn (perform 'ask) nil)
                                     (sb-effects::effect-barrier () t))
                                   (handler-case (progn (cancel k) nil)
                                     (sb-effects::effect-barrier () t)))))
                      (sb-thread:signal-semaphore done))))))
               (assert (sb-thread:wait-on-semaphore done :timeout 10))
               (assert result)
               (perform 'ask))
           (ask (next) (resume next :after)))))
    (assert (eq :cancelled (cancel k)))))

;;; Thread exit and EXIT use catch tags on the thread's original stack.
;;; From a handled computation they must unwind every segment first.
(with-test (:name :thread-exit-from-handler)
  (flet ((run (function)
           (let* ((cleanups 0)
                  (thread (sb-thread:make-thread
                           (lambda ()
                             (handle (handle (unwind-protect (funcall function)
                                               (incf cleanups))
                                       (emit (k value) (resume k value)))
                               (ask (k) (resume k 1)))))))
             (let ((values (multiple-value-list
                            (sb-thread:join-thread thread :default :aborted
                                                          :timeout 10))))
               (assert (= cleanups 1))
               values))))
    (assert (equal '(:aborted :abort) (run #'sb-thread:abort-thread)))
    (assert (equal '(1 2) (run (lambda () (sb-thread:return-from-thread (values 1 2))))))
    (assert (equal '(:aborted :abort) (run (lambda () (abort)))))
    ;; After resuming, and from a clause running on an intermediate stack.
    (assert (equal '(3) (run (lambda ()
                               (sb-thread:return-from-thread (+ 2 (perform 'ask)))))))
    (let ((thread (sb-thread:make-thread
                   (lambda ()
                     (handle (handle (perform 'ask)
                               (ask (k) (declare (ignore k))
                                 (sb-thread:return-from-thread :clause)))
                       (emit (k value) (resume k value)))))))
      (assert (eq :clause (sb-thread:join-thread thread :timeout 10))))))

(with-test (:name :terminate-thread-in-handler)
  (let* ((ready (sb-thread:make-semaphore))
         (cleanups 0)
         (thread (sb-thread:make-thread
                  (lambda ()
                    (handle (unwind-protect
                                 (progn (sb-thread:signal-semaphore ready)
                                        (sleep 60))
                              (incf cleanups))
                      (ask (k) (resume k 1)))))))
    (sb-thread:wait-on-semaphore ready)
    (sb-thread:terminate-thread thread)
    (assert (eq :terminated
                (sb-thread:join-thread thread :default :terminated :timeout 10)))
    (assert (= cleanups 1))))

(with-test (:name :exit-from-handler)
  (let ((status (process-exit-code
                 (run-program sb-ext:*runtime-pathname*
                              `("--core" ,(namestring sb-ext:*core-pathname*)
                                "--noinform" "--no-sysinit" "--no-userinit"
                                "--non-interactive" "--eval"
                                "(progn (sb-effects:deffect cl-user::ask ())
                                   (sb-effects:handle
                                    (progn (sb-effects:perform 'cl-user::ask)
                                           (sb-ext:exit :code 7))
                                    (cl-user::ask (k) (sb-effects:resume k 1))))")))))
    (assert (= status 7))))

;;; THROW, RETURN-FROM and GO to a target outside the handler unwind the
;;; computation's stack and complete on the stack owning the target.
(defmacro with-ask (&body body)
  `(handle (progn ,@body) (ask (k) (resume k 1))))

(with-test (:name :nonlocal-exit-across-handler)
  (assert (equal '(1 2) (multiple-value-list
                         (catch 'out (with-ask (throw 'out (values 1 2)))))))
  (assert (eql 1 (block out (with-ask (return-from out 1)))))
  (assert (null (multiple-value-list (block out (with-ask (return-from out (values)))))))
  (assert (equal '(1 2 3 4 5 6 7 8)
                 (multiple-value-list
                  (block out (with-ask (return-from out (values 1 2 3 4 5 6 7 8)))))))
  (let ((x 0))
    (tagbody
       (with-ask (setq x 1) (go out))
       (setq x 2)
     out)
    (assert (= x 1)))
  (assert (eql 2 (dolist (x '(1 2 3)) (with-ask (when (= x 2) (return x))))))
  ;; After a resumption, and with shallow handlers.
  (assert (eql 2 (block out (with-ask (return-from out (1+ (perform 'ask)))))))
  (assert (eq :shallow
              (catch 'out
                (handle-shallow (progn (perform 'ask) (throw 'out :shallow))
                  (ask (k) (resume-with k 1))))))
  ;; The values survive a collection during the unwind.
  (assert (equal '((1 2 3) "four")
                 (multiple-value-list
                  (catch 'out
                    (with-ask (unwind-protect
                                   (throw 'out (values (list 1 2 3) (copy-seq "four")))
                                (gc)))))))
  ;; From a compiled local function that keeps the exit in a closure.
  (assert (eq :closure
              (block out
                (let ((exit (lambda (value) (return-from out value))))
                  (with-ask (mapc exit '(:closure :unreached)))))))
  ;; The stacks are reusable afterwards.
  (dotimes (i 2000)
    (assert (eql i (catch 'out (with-ask (throw 'out i))))))
  (assert (eql 2 (with-ask (1+ (perform 'ask))))))

(with-test (:name :nonlocal-exit-across-nested-handlers)
  ;; Every segment runs its cleanups, innermost first.
  (let ((log nil))
    (assert (eq :out
                (catch 'out
                  (unwind-protect
                       (handle (unwind-protect
                                    (with-ask
                                      (unwind-protect
                                           (progn (perform 'ask) (perform 'emit 1)
                                                  (throw 'out :out))
                                        (push :inner log)))
                                 (push :middle log))
                         (emit (k value) (resume k value)))
                    (push :outer log)))))
    (assert (equal '(:outer :middle :inner) log)))
  (assert (eq :out
              (block out
                (handle (with-ask (perform 'emit 1) (return-from out :out))
                  (emit (k value) (resume k value))))))
  ;; A target between two handlers leaves the outer one running.
  (assert (equal '(:middle 5)
                 (handle (list (catch 'middle (with-ask (throw 'middle :middle)))
                               (perform 'emit 5))
                   (emit (k value) (resume k value)))))
  (assert (equal '(:middle 5)
                 (handle (list (block middle (with-ask (return-from middle :middle)))
                               (perform 'emit 5))
                   (emit (k value) (resume k value)))))
  ;; The nearest catch wins, as on a single stack.
  (assert (equal '(:near)
                 (catch 'out
                   (handle (list (catch 'out (with-ask (throw 'out :near))))
                     (emit (k value) (resume k value))))))
  ;; A clause running on an intermediate stack exits past both handlers.
  (let ((cleanups 0))
    (assert (eq :clause
                (block out
                  (handle (handle (unwind-protect (perform 'ask) (incf cleanups))
                            (ask (k) (declare (ignore k)) (return-from out :clause)))
                    (emit (k value) (resume k value))))))
    (assert (= cleanups 1))))

(with-test (:name :invalid-nonlocal-exit-in-handler)
  ;; A missing tag signals at the THROW, before unwinding anything.
  (let ((unwound nil))
    (assert (eq :error
                (with-ask
                  (block nil
                    (handler-bind ((control-error
                                     (lambda (c)
                                       (declare (ignore c))
                                       (assert (not unwound))
                                       (return :error))))
                      (unwind-protect (throw 'nowhere 1)
                        (setq unwound t))))))))
  ;; So does an exit to a block that has returned.
  (let ((exit (block out (with-ask (lambda () (return-from out :late))))))
    (assert (eq :error
                (with-ask (handler-case (funcall exit)
                            (control-error () :error)))))))

;;; Generators and schedulers built from resumptions that are each used
;;; exactly once.
(deffect pause ())

(defun make-generator (function)
  ;; Return a thunk yielding (VALUES ITEM T) and then (VALUES NIL NIL).
  (let ((k nil) (started nil))
    (lambda ()
      (multiple-value-bind (item next)
          (cond ((not started)
                 (setf started t)
                 (handle (progn (funcall function) (values nil nil))
                   (emit (k item) (values item k))))
                (k (resume (shiftf k nil) nil))
                (t (values nil nil)))
        (setf k next)
        (values item (and next t))))))

(with-test (:name :generators)
  (release-leaked)
  (let ((squares (make-generator (lambda () (dotimes (i 5) (perform 'emit (* i i)))))))
    (assert (equal '(0 1 4 9 16)
                   (loop for (item more) = (multiple-value-list (funcall squares))
                         while more collect item)))
    (assert (equal '(nil nil) (multiple-value-list (funcall squares)))))
  ;; Two generators interleave, and a generator can consume another.
  (let ((evens (make-generator (lambda () (loop for i from 0 by 2 do (perform 'emit i)))))
        (odds (make-generator (lambda () (loop for i from 1 by 2 do (perform 'emit i))))))
    (assert (equal '(0 1 2 3 4 5 6 7)
                   (loop repeat 4 collect (funcall evens) collect (funcall odds))))
    (let ((sums (make-generator
                 (lambda ()
                   (loop (perform 'emit (+ (funcall evens) (funcall odds))))))))
      (assert (equal '(17 21 25) (loop repeat 3 collect (funcall sums)))))
    ;; A generator created inside another computation outlives it.
    (let ((inner (handle (progn (perform 'ask)
                                (make-generator
                                 (lambda () (loop for i from 10 do (perform 'emit i)))))
                   (ask (k) (resume k nil)))))
      (assert (equal '(10 11 12) (loop repeat 3 collect (funcall inner))))
      (assert (= 14 (handle (+ (perform 'ask) (funcall inner))
                      (ask (k) (resume k 1)))))))
  ;; The infinite ones are still suspended. Collections move their data.
  (assert (= 4 (sb-effects::parked-resumption-count)))
  (let ((items (make-generator
                (lambda ()
                  (dotimes (i 2000)
                    (perform 'emit (list i (make-string 10 :initial-element #\x))))))))
    (dotimes (i 2000)
      (when (zerop (mod i 500)) (gc :full t))
      (assert (= i (first (funcall items)))))
    (assert (not (nth-value 1 (funcall items)))))
  ;; An abandoned generator must still be cancelled by its owner.
  (let* ((cleanups 0)
         (k (nth-value 1 (handle (unwind-protect (loop (perform 'emit 1))
                                   (incf cleanups))
                           (emit (k item) (values item k))))))
    (assert (zerop cleanups))
    (assert (eq :cancelled (cancel k)))
    (assert (= cleanups 1))))

(defun run-tasks (tasks)
  ;; Round robin. Each task runs until it pauses or returns.
  (let* ((queue (list nil)) (tail queue))
    (flet ((enqueue (k) (setf tail (setf (cdr tail) (list k)))))
      (dolist (task tasks)
        (let ((k (handle (progn (funcall task) nil) (pause (k) k))))
          (when k (enqueue k))))
      (loop while (cdr queue)
            do (let ((k (resume (car (setf queue (cdr queue))))))
                 (when k (enqueue k)))))))

(with-test (:name :scheduler)
  (release-leaked)
  (let ((log nil))
    (run-tasks (loop for id below 3
                     collect (let ((id id))
                               (lambda ()
                                 (dotimes (step 3)
                                   (push (list id step) log)
                                   (perform 'pause))))))
    (assert (equal '((0 0) (1 0) (2 0) (0 1) (1 1) (2 1) (0 2) (1 2) (2 2))
                   (reverse log))))
  ;; Many tasks, each suspended many times, with collections in between.
  (let* ((n 1000)
         (totals (make-array n :initial-element 0)))
    (run-tasks (loop for id below n
                     collect (let ((id id))
                               (lambda ()
                                 (dotimes (step 10)
                                   (incf (svref totals id) (length (list id step)))
                                   (when (and (= id 500) (= step 5)) (gc))
                                   (perform 'pause))))))
    (assert (every (lambda (total) (= total 20)) totals)))
  ;; A task can pause from inside its own handlers, and use a generator
  ;; across its pauses.
  (let ((log nil))
    (run-tasks
     (loop for id below 2
           collect (let ((id id))
                     (lambda ()
                       (let ((numbers (make-generator
                                       (lambda () (loop for i from 0 do (perform 'emit i))))))
                         (handle (dotimes (step 3)
                                   (push (list id (funcall numbers) (perform 'ask)) log)
                                   (perform 'pause))
                           (ask (k) (resume k :asked)))
                         ;; Leave no generator suspended.
                         (assert (eql 3 (funcall numbers))))))))
    (assert (equal '((0 0 :asked) (1 0 :asked) (0 1 :asked) (1 1 :asked)
                     (0 2 :asked) (1 2 :asked))
                   (reverse log))))
  ;; Each of the two tasks leaves its infinite generator suspended.
  (assert (= 2 (sb-effects::parked-resumption-count))))

;;; A resumption is an ordinary object for the printer, DESCRIBE, the
;;; inspector and type tests.
(with-test (:name :resumption-objects)
  (let* ((active nil)
         (k (handle (progn (perform 'emit 1) (perform 'ask))
              (emit (k value)
                (declare (ignore value))
                (setf active (list (sb-effects:resumption-state k)
                                   (princ-to-string k)))
                k)
              (ask (k) (resume k :done)))))
    (assert (typep k 'sb-effects:resumption))
    (assert (sb-effects:resumption-p k))
    (assert (not (sb-effects:resumption-p 42)))
    (assert (eq :active (first active)))
    (assert (search "EMIT active" (second active)))
    (assert (eq 'emit (sb-effects:resumption-operation k)))
    (assert (eq sb-thread:*current-thread* (sb-effects:resumption-owner k)))
    (assert (eq :suspended (sb-effects:resumption-state k)))
    (assert (search "EMIT suspended" (princ-to-string k)))
    (assert (search "OPERATION" (with-output-to-string (s) (describe k s))))
    ;; Another thread sees that it is unspent, without following it.
    (assert (equal '(:live t)
                   (sb-thread:join-thread
                    (sb-thread:make-thread
                     (lambda ()
                       (list (sb-effects:resumption-state k)
                             (and (search "EMIT live" (princ-to-string k)) t)))))))
    (assert (member k (sb-effects:list-resumptions)))
    (assert (eq :done (resume k nil)))
    (assert (eq :consumed (sb-effects:resumption-state k)))
    (assert (search "EMIT consumed" (princ-to-string k)))
    (assert (not (member k (sb-effects:list-resumptions))))
    ;; A declined handle that stayed in its clause is spent as well.
    (let ((declined nil))
      (assert (eq :declined
                  (handle (perform 'ask)
                    (ask (k) (setf declined (princ-to-string k)) :declined))))
      (assert (search "ASK active" declined)))))

(with-test (:name :list-resumptions)
  ;; Most recently suspended first, and only what is still suspended.
  (let* ((before (sb-effects:list-resumptions))
         (a (park-for-allocation :deep))
         (b (park-for-allocation :shallow))
         (c (park-for-allocation :deep)))
    (flet ((mine () (butlast (sb-effects:list-resumptions) (length before))))
      (assert (equal (list c b a) (mine)))
      (assert (eq :cancelled (cancel b)))
      (assert (equal (list c a) (mine)))
      (assert (= 1 (resume c 1)))
      (assert (= 2 (resume a 2)))
      (assert (null (mine)))
      (assert (equal before (sb-effects:list-resumptions))))
    ;; Each thread sees its own.
    (assert (null (sb-thread:join-thread
                   (sb-thread:make-thread #'sb-effects:list-resumptions))))))

;;; SEARCH-ROOTS explains what a suspended computation keeps alive.
(defun park-holding (object)
  (handle (progn (perform 'ask) object) (ask (k) k)))

(with-test (:name :search-roots-suspended-computation)
  (let* ((object (list :held-by-a-suspended-computation))
         (weak (make-weak-pointer object))
         (k (park-holding object)))
    (setf object nil)
    (sb-sys:scrub-control-stack)
    (gc :full t)
    (assert (weak-pointer-value weak))
    (let ((path (sb-ext:search-roots weak :criterion :oldest :print nil)))
      (assert path))
    (assert (equal '(:held-by-a-suspended-computation) (resume k nil)))))

;;; The example in doc/internals/README.md, "Using a resumption exactly once".
(deffect yield (item))

(defstruct gen k started function)

(defun next (gen)
  (multiple-value-bind (item k)
      (cond ((not (gen-started gen))
             (setf (gen-started gen) t)
             (handle (progn (funcall (gen-function gen)) (values nil nil))
               (yield (k item) (values item k))))
            ((gen-k gen) (resume (shiftf (gen-k gen) nil) nil))
            (t (values nil nil)))
    (setf (gen-k gen) k)
    (values item (and k t))))

(defun naturals () (loop for i from 0 do (perform 'yield i)))

(defun take-3-leaky ()
  (let ((g (make-gen :function #'naturals)))
    (list (next g) (next g) (next g))))

(defun close-gen (gen)
  (let ((k (shiftf (gen-k gen) nil)))
    (when k (cancel k))))

(defmacro with-generator ((var &body body) &body forms)
  `(let ((,var (make-gen :function (lambda () ,@body))))
     (unwind-protect (progn ,@forms)
       (close-gen ,var))))

(defun take-3 ()
  (with-generator (g (naturals))
    (list (next g) (next g) (next g))))

(with-test (:name :generator-scope)
  (release-leaked)
  (let ((before (sb-effects::parked-resumption-count)))
    (dotimes (i 100) (assert (equal '(0 1 2) (take-3))))
    (assert (eq :out (catch 'out
                       (with-generator (g (naturals))
                         (next g)
                         (throw 'out :out)))))
    (with-generator (g (progn (perform 'yield 1) (perform 'yield 2)))
      (assert (equal '(1 t) (multiple-value-list (next g))))
      (assert (equal '(2 t) (multiple-value-list (next g))))
      (assert (equal '(nil nil) (multiple-value-list (next g))))
      (assert (equal '(nil nil) (multiple-value-list (next g)))))
    (assert (= before (sb-effects::parked-resumption-count)))
    ;; Dropping a generator leaks it until the thread exits, and the
    ;; thread then runs its cleanups.
    (let ((cleanups 0))
      (sb-thread:join-thread
       (sb-thread:make-thread
        (lambda ()
          (dotimes (i 5)
            (let ((g (make-gen :function (lambda ()
                                           (unwind-protect (naturals)
                                             (incf cleanups))))))
              (next g)))
          (gc :full t)
          (assert (= 5 (length (sb-effects:list-resumptions)))))))
      (assert (= 5 cleanups)))
    (assert (equal '(0 1 2) (take-3-leaky)))
    (let ((leaked (first (sb-effects:list-resumptions))))
      (assert (= (1+ before) (sb-effects::parked-resumption-count)))
      (cancel leaked))))

;;; Only the stack that is unwinding must stay put. Its cleanups can
;;; finish, resume and start other computations.
(with-test (:name :effects-in-unwinding-cleanup)
  (release-leaked)
  (let ((before (sb-effects::parked-resumption-count)))
    (flet ((park () (handle (loop (perform 'yield 1)) (yield (k item) item k))))
      (let ((k (park)))
        (assert (eql 2 (catch 'out (unwind-protect (throw 'out 2) (cancel k))))))
      (let ((k (park)))
        (assert (eql 2 (catch 'out (unwind-protect (throw 'out 2)
                                     (cancel (resume k nil)))))))
      (let ((k (handle (handler-case (loop (perform 'yield 1)) (error () :stopped))
                 (yield (k item) item k)))
            result)
        (assert (eql 3 (block out
                         (unwind-protect (return-from out 3)
                           (setf result (discontinue k (make-condition 'error)))))))
        (assert (eq :stopped result))))
    ;; A handler that lives entirely inside the cleanup.
    (assert (eql 2 (catch 'out
                     (unwind-protect (throw 'out 2)
                       (assert (= 6 (handle (* 2 (perform 'ask))
                                      (ask (k) (resume k 3)))))))))
    ;; A generator driven to its end inside the cleanup.
    (let (seen)
      (catch 'out
        (unwind-protect (throw 'out 2)
          (let ((k (handle (dotimes (i 3) (perform 'yield i))
                     (yield (k item) (push item seen) k))))
            (loop while k do (setf k (resume k nil))))))
      (assert (equal '(2 1 0) seen)))
    ;; The values in flight survive handlers and a collection.
    (assert (equal '(1 2 3 4 5 6 7 8 9 10)
                   (multiple-value-list
                    (catch 'out
                      (unwind-protect (throw 'out (values 1 2 3 4 5 6 7 8 9 10))
                        (dotimes (i 100)
                          (handle (list (perform 'ask) i)
                            (ask (k) (resume k (make-list 50)))))
                        (gc))))))
    ;; The same on a child stack, whose exit crosses its handler.
    (assert (eql 2 (catch 'out
                     (handle (unwind-protect (throw 'out 2)
                               (assert (= 6 (handle (* 2 (perform 'ask))
                                              (ask (k) (resume k 3))))))
                       (yield (k item) item (resume k nil))))))
    ;; Suspending the unwinding stack is still refused, directly and
    ;; from a computation the cleanup started.
    (assert (eq :refused
                (handle (catch 'out
                          (unwind-protect (throw 'out 2)
                            (handler-case (perform 'ask)
                              (sb-effects:effect-barrier () (throw 'out :refused)))))
                  (ask (k) (resume k 1)))))
    (assert (eq :refused
                (handle (catch 'out
                          (unwind-protect (throw 'out 2)
                            (handler-case
                                (handle (perform 'ask)
                                  (yield (k item) item (resume k 1)))
                              (sb-effects:effect-barrier () (throw 'out :refused)))))
                  (ask (k) (resume k 1)))))
    (assert (= before (sb-effects::parked-resumption-count)))))

;;; A backtrace continues from a handled computation into the frames
;;; that started or resumed it.
(defvar *frames*)
(declaim (notinline bt-leaf bt-mid bt-caller bt-outer bt-nested bt-shallow
                    bt-clause bt-make bt-resume bt-condition bt-cleanup bt-locals))

;; The named functions on the call chain, innermost first.
(defun frame-names ()
  (loop for (name) in (sb-debug:list-backtrace)
        when (and (symbolp name) (eq (symbol-package name) (find-package "CL-USER")))
          collect name))

(defun bt-leaf () (setf *frames* (frame-names)) 1)
(defun bt-mid () (1+ (bt-leaf)))
(defun bt-caller () (1+ (handle (1+ (bt-mid)) (ask (k) (resume k 1)))))
(defun bt-outer () (1+ (bt-caller)))

(defun starts-with (expected frames)
  (equal expected (subseq frames 0 (min (length expected) (length frames)))))

(with-test (:name :backtrace-through-handler :skipped-on :interpreter)
  (assert (= 5 (bt-outer)))
  (assert (starts-with '(frame-names bt-leaf bt-mid bt-caller bt-outer) *frames*))
  ;; The walk reaches the thread's first frame.
  (let (bottom)
    (handle (setf bottom (first (car (last (sb-debug:list-backtrace))))))
    (assert (equal bottom (first (car (last (sb-debug:list-backtrace)))))))
  ;; A fresh thread has its own chain.
  (sb-thread:join-thread
   (sb-thread:make-thread
    (lambda ()
      (bt-outer)
      (assert (starts-with '(frame-names bt-leaf bt-mid bt-caller bt-outer) *frames*))))))

(defun bt-nested ()
  ;; Not a tail call, so that this frame stays on the chain.
  (values
   (handle (1+ (handle (1+ (handle (1+ (bt-mid))
                            (emit (k v) v (resume k))))
                (ask (k) (resume k 1))))
     (pair (k l r) l r (resume k)))))

(defun bt-shallow ()
  (1+ (handle-shallow (1+ (bt-mid)) (ask (k) (resume-with k 1)))))

(with-test (:name :backtrace-through-nested-handlers :skipped-on :interpreter)
  (assert (= 5 (bt-nested)))
  (assert (starts-with '(frame-names bt-leaf bt-mid bt-nested) *frames*))
  (assert (= 1 (count 'bt-nested *frames*)))
  (assert (= 4 (bt-shallow)))
  (assert (starts-with '(frame-names bt-leaf bt-mid bt-shallow) *frames*)))

;; A clause runs on its driver's stack. The suspended computation is not
;; on its call chain.
(defun bt-clause ()
  (values
   (handle (progn (bt-mid) (perform 'ask))
     (ask (k) (bt-leaf) (resume k 1)))))

(with-test (:name :backtrace-from-clause :skipped-on :interpreter)
  (bt-clause)
  (assert (starts-with '(frame-names bt-leaf bt-clause) *frames*))
  (assert (not (member 'bt-mid *frames*)))
  ;; A clause of a handler installed inside another computation.
  (handle (bt-clause))
  (assert (starts-with '(frame-names bt-leaf bt-clause) *frames*)))

;; A suspended computation belongs to whoever resumes it.
(defun bt-make ()
  (handle (progn (perform 'yield 1) (bt-mid)) (yield (k item) item k)))
(defun bt-resume (k) (1+ (resume k nil)))
(declaim (notinline bt-outer-resume))
(defun bt-outer-resume (k) (1+ (handle (bt-resume k))))

(with-test (:name :backtrace-follows-resumer :skipped-on :interpreter)
  (assert (= 3 (bt-resume (bt-make))))
  (assert (starts-with '(frame-names bt-leaf bt-mid bt-resume) *frames*))
  (assert (not (member 'bt-make *frames*)))
  ;; Resumed from inside another computation.
  (let ((k (bt-make)))
    (assert (= 4 (bt-outer-resume k))))
  (assert (starts-with '(frame-names bt-leaf bt-mid bt-resume bt-outer-resume) *frames*)))

;; In a condition handler for an error signalled in the computation, and
;; in a cleanup while an exit crosses the handler.
(defun bt-condition ()
  (values
   (catch 'done
     (handler-bind ((error (lambda (c) c (bt-leaf) (throw 'done :handled))))
       (handle (error "inside"))))))

(defun bt-cleanup ()
  (values
   (catch 'out
     (handle (unwind-protect (throw 'out 1) (bt-leaf))))))

(with-test (:name :backtrace-in-handler-and-cleanup :skipped-on :interpreter)
  (setf *frames* nil)
  (assert (eq :handled (bt-condition)))
  (assert (eq 'bt-leaf (second *frames*)))
  (assert (member 'bt-condition *frames*))
  (assert (eql 1 (bt-cleanup)))
  (assert (starts-with '(frame-names bt-leaf bt-cleanup) *frames*)))

;; Frames beneath the handler are complete frames: their arguments can
;; be read.
(defun bt-locals (x)
  (declare (optimize debug))
  (list (handle (assoc 'bt-locals (sb-debug:list-backtrace))) x))

(with-test (:name :backtrace-parent-frame-arguments :skipped-on :interpreter)
  (assert (equal '((bt-locals :marker) :marker) (bt-locals :marker))))

(with-test (:name :backtrace-repeated :skipped-on :interpreter)
  (dotimes (i 1000)
    (when (zerop (mod i 100)) (gc))
    (bt-nested)
    (assert (starts-with '(frame-names bt-leaf bt-mid bt-nested) *frames*)))
  (handle (handle (progn (gc :full t) (bt-mid))))
  (assert (starts-with '(frame-names bt-leaf bt-mid) *frames*)))

;; A frame beneath the handler cannot be unwound to from inside it.
;;; The debugger's RETURN and RESTART-FRAME reach a frame beneath a
;;; handler: every stack above it is unwound first, cleanups included.
(defvar *unwind-log*)
(declaim (notinline unwind-target unwind-from-child find-named-frame))
(defun find-named-frame (name)
  (do ((f (sb-di:top-frame) (sb-di:frame-down f)))
      ((null f) (error "no frame for ~S" name))
    (when (eq name (sb-di:debug-fun-name (sb-di:frame-debug-fun f)))
      (return f))))

(defun unwind-from-child (name thunk)
  (unwind-protect
       (let ((frame (find-named-frame name)))
         (assert (sb-di::frame-on-attached-stack-p frame))
         (sb-debug:unwind-to-frame-and-call frame thunk))
    (push :child *unwind-log*)))

(defun unwind-target (depth thunk)
  (declare (optimize (debug 2)))
  (unwind-protect
       (values
        (labels ((nest (n)
                   (if (zerop n)
                       (unwind-from-child 'unwind-target thunk)
                       (values
                        (handle (unwind-protect (nest (1- n))
                                  (push n *unwind-log*))
                          (ask (k) (resume k 0)))))))
          (nest depth)))
    (push :target *unwind-log*)))

(with-test (:name :unwind-to-frame-outside-handler :skipped-on :interpreter)
  (release-leaked)
 (let ((parked (sb-effects::parked-resumption-count)))
  (dolist (depth '(1 3))
    (let ((*unwind-log* nil))
      ;; The thunk runs in place of the frame, after its cleanups and
      ;; with its bindings undone.
      (assert (equal (multiple-value-list
                      (unwind-target depth
                                     (lambda ()
                                       (push :thunk *unwind-log*)
                                       (values :jumped 2 3))))
                     '(:jumped 2 3)))
      (assert (equal (reverse *unwind-log*)
                     (append '(:child)
                             (loop for i from 1 to depth collect i)
                             '(:target :thunk))))))
  ;; Handlers work afterwards, and stacks are returned.
  (dotimes (i 500)
    (let ((*unwind-log* nil))
      (assert (eql i (unwind-target 2 (lambda () i))))))
  (assert (= 7 (handle (+ 3 (perform 'ask)) (ask (k) (resume k 4)))))
  (assert (= parked (sb-effects::parked-resumption-count)))))

;;; A target between two handlers leaves the outer one running.
(declaim (notinline unwind-middle))
(defun unwind-middle (thunk)
  (declare (optimize (debug 2)))
  (values (handle (unwind-from-child 'unwind-middle thunk)
            (ask (k) (resume k 1)))))

(with-test (:name :unwind-to-frame-between-handlers :skipped-on :interpreter)
  (let ((*unwind-log* nil))
    (assert (= 12 (handle (+ (unwind-middle (lambda () 10))
                             (perform 'yield 2))
                    (yield (k v) (resume k v)))))
    (assert (equal *unwind-log* '(:child)))))

;;; The implementation's own frames are left out of a call chain unless
;;; asked for. RESUME itself calls the implementation in tail position,
;;; so the function that called RESUME comes next.
(defvar *all-frames*)
(declaim (notinline bt-all))
(defun bt-all ()
  (let (frames)
    (sb-debug:map-backtrace
     (lambda (frame)
       (push (cons (sb-di:frame-number frame)
                   (sb-di:debug-fun-name (sb-di:frame-debug-fun frame)))
             frames))
     :from :current-frame)
    (setf *all-frames* (nreverse frames))))

(defun internal-effect-name-p (name)
  (loop while (consp name) do (setf name (cadr (member :in name))))
  (and (symbolp name)
       (eq (symbol-package name) (find-package "SB-EFFECTS"))
       (not (eq :external (nth-value 1 (find-symbol (symbol-name name) "SB-EFFECTS"))))))

(defun check-frame-numbers ()
  (loop for (number) in *all-frames*
        for i from (car (first *all-frames*))
        do (assert (= i number))))

(defun check-visible-frames (&rest expected)
  ;; No internal frame, and no gap in the numbering.
  (assert (notany #'internal-effect-name-p (mapcar #'cdr *all-frames*)))
  (check-frame-numbers)
  (dolist (name expected)
    (assert (member name *all-frames* :key #'cdr :test #'equal))))

(declaim (notinline bt-hide-caller bt-hide-clause bt-hide-resume))
(defun bt-hide-caller () (values (handle (handle (progn (bt-all) 1)))))
(defun bt-hide-clause ()
  (values (handle (perform 'ask) (ask (k) (bt-all) (resume k 1)))))
(defun bt-hide-resume (k) (values (resume k nil)))

(with-test (:name :backtrace-hides-internal-frames :skipped-on :interpreter)
  (bt-hide-caller)
  (check-visible-frames 'bt-all 'bt-hide-caller)
  ;; The computation's first frame is followed by the caller of HANDLE.
  (let ((tail (member '(lambda () :in bt-hide-caller) *all-frames*
                      :key #'cdr :test #'equal)))
    ;; The outer computation called the inner handler in tail position.
    (assert (eq 'bt-hide-caller (cdr (second tail)))))
  (bt-hide-clause)
  (check-visible-frames 'bt-all 'bt-hide-clause)
  (bt-hide-resume (handle (progn (perform 'yield 1) (bt-all)) (yield (k item) item k)))
  (check-visible-frames 'bt-all 'bt-hide-resume)
  ;; An error signalled by the implementation appears to come from the
  ;; function that used the resumption.
  (let ((k (handle (perform 'yield 1) (yield (k item) item k))))
    (cancel k)
    (setf *all-frames* nil)
    (ignore-errors
     (handler-bind ((sb-effects:consumed-resumption
                      (lambda (c) c (bt-all))))
       (bt-hide-resume k))))
  (check-visible-frames 'bt-all 'error 'bt-hide-resume))

(with-test (:name :backtrace-shows-internal-frames :skipped-on :interpreter)
  (let ((sb-debug:*show-effect-internal-frames* t))
    (bt-hide-caller)
    (assert (= 2 (count 'sb-effects::enter-handler *all-frames* :key #'cdr)))
    (assert (= 2 (count 'sb-effects::%run-handler *all-frames* :key #'cdr)))
    (assert (member 'bt-hide-caller *all-frames* :key #'cdr))
    (check-frame-numbers))
  (bt-hide-caller)
  (check-visible-frames 'bt-hide-caller))

;;; A backtrace that starts from a trap or from an interruption, not
;;; from an ordinary call, also continues beneath the handler.
(declaim (notinline trap-leaf trap-caller spin-leaf spin-caller))
(defun trap-leaf (x)
  (declare (optimize (safety 3) (debug 2)))
  (values (car x) 1))
(defun trap-caller (x)
  (list (values (handle (trap-leaf x) (ask (k) (resume k 1))))))

(with-test (:name :backtrace-from-trap-in-handler :skipped-on :interpreter)
  (let ((names (block nil
                 (handler-bind ((type-error
                                  (lambda (c)
                                    (declare (ignore c))
                                    (return (mapcar #'car (sb-debug:list-backtrace))))))
                   (trap-caller 5)))))
    (assert (member 'trap-caller (member 'trap-leaf names)))
    (assert (notany #'internal-effect-name-p names))))

(defvar *spin-stop*)
(defun spin-leaf (n)
  (declare (optimize (debug 2)))
  (loop until *spin-stop* do (setf n (logxor n (sxhash n))))
  n)
(defun spin-caller ()
  (list (values (handle (list (values (handle (spin-leaf 3)
                                        (ask (k) (resume k 1)))))
                  (ask (k) (resume k 1))))))

(with-test (:name :backtrace-from-interruption-in-handler :skipped-on :interpreter)
  (setf *spin-stop* nil)
  (let* ((thread (sb-thread:make-thread #'spin-caller))
         (done (sb-thread:make-semaphore))
         (names nil)
         (leaf 0))
    (sleep 0.1)
    (dotimes (i 50)
      (sb-thread:interrupt-thread
       thread (lambda ()
                (setf names (mapcar #'car (sb-debug:list-backtrace)))
                (sb-thread:signal-semaphore done)))
      (assert (sb-thread:wait-on-semaphore done :timeout 10))
      ;; An interruption can land where the innermost frame is not
      ;; set up, with or without a handler. The caller beneath both
      ;; handlers is there every time.
      (assert (member 'spin-caller names))
      (when (member 'spin-caller (member 'spin-leaf names)) (incf leaf))
      (assert (notany #'internal-effect-name-p names)))
    (assert (> leaf 25))
    (setf *spin-stop* t)
    (sb-thread:join-thread thread)))

;;; Unwinding to a frame checks that the stack still has it.
(declaim (notinline returned-frame stale-creator stale-resumer))
(defun returned-frame ()
  (declare (optimize (debug 2)))
  (values (sb-di:top-frame)))

(with-test (:name :unwind-to-returned-frame)
  (let ((frame (returned-frame)))
    (assert-error (sb-debug:unwind-to-frame-and-call frame (lambda () :no))
                  control-error))
  ;; The same from inside a handler, for a frame of its own stack and
  ;; for one beneath it.
  (assert (equal '(:refused :refused)
                 (let ((outer (returned-frame)))
                   (handle (flet ((try (frame)
                                    (handler-case
                                        (sb-debug:unwind-to-frame-and-call
                                         frame (lambda () :no))
                                      (control-error () :refused))))
                             (list (try (returned-frame)) (try outer)))
                     (ask (k) (resume k 0)))))))

;;; A frame object kept across a suspension names a frame that has
;;; returned, even when the resumer's frames now cover its address.
(defvar *kept-frame*)
(defun stale-creator ()
  (declare (optimize (debug 2)))
  (values
   (handle (progn
             (setf *kept-frame* (find-named-frame 'stale-creator))
             (assert (sb-di::frame-on-attached-stack-p *kept-frame*))
             (perform 'yield 1)
             (handler-case
                 (sb-debug:unwind-to-frame-and-call *kept-frame* (lambda () :jumped))
               (control-error () :refused)))
     (yield (k item) item k))))
(defun stale-resumer (k)
  (declare (optimize (debug 2)))
  (let ((pad (list 1 2 3)))
    (declare (ignorable pad))
    (values (resume k nil))))

(with-test (:name :unwind-to-frame-kept-across-suspension :skipped-on :interpreter)
  (dotimes (i 20)
    (assert (eq :refused (stale-resumer (stale-creator))))))

;;; The frames that switch stacks are not targets.
(with-test (:name :unwind-to-internal-frame)
  (let (cleanup)
    (assert (eq :refused
                (handle
                    (unwind-protect
                         (let* ((sb-debug:*show-effect-internal-frames* t)
                                (frame (do ((f (sb-di:top-frame) (sb-di:frame-down f)))
                                           ((and (sb-di::frame-on-attached-stack-p f)
                                                 (sb-di::effect-internal-frame-p f))
                                            f))))
                           (handler-case
                               (sb-debug:unwind-to-frame-and-call frame (lambda () :jumped))
                             (control-error () :refused)))
                      (setf cleanup t))
                  (ask (k) (resume k 0)))))
    (assert cleanup)))

;;; Through a shallow handler, and to the function that resumed a
;;; computation started elsewhere. Interrupts are enabled afterwards.
(declaim (notinline unwind-shallow unwind-resumer start-unwinder))
(defun unwind-shallow (thunk)
  (declare (optimize (debug 2)))
  (values (handle-shallow (unwind-from-child 'unwind-shallow thunk)
            (ask (k) (resume k 1)))))
(defun start-unwinder (thunk)
  (handle (progn (perform 'yield 1)
                 (unwind-from-child 'unwind-resumer thunk))
    (yield (k item) item k)))
(defun unwind-resumer (k)
  (declare (optimize (debug 2)))
  (values (resume k nil)))

(with-test (:name :unwind-to-frame-shallow-and-resumer :skipped-on :interpreter)
  (release-leaked)
  (let ((parked (sb-effects::parked-resumption-count)))
    (let ((*unwind-log* nil))
      (assert (equal '(:shallow t)
                     (unwind-shallow (lambda () (list :shallow sb-sys:*interrupts-enabled*)))))
      (assert (equal *unwind-log* '(:child))))
    (let ((*unwind-log* nil))
      (assert (eq :resumer (unwind-resumer (start-unwinder (lambda () :resumer)))))
      (assert (equal *unwind-log* '(:child))))
    (assert sb-sys:*interrupts-enabled*)
    (assert (= 5 (handle (+ 1 (perform 'ask)) (ask (k) (resume k 4)))))
    (assert (= parked (sb-effects::parked-resumption-count)))))

;;; The debugger commands themselves, on a frame beneath the handler.
(defvar *command-count*)
(declaim (notinline command-leaf command-caller))
(defun command-leaf ()
  (if (< (incf *command-count*) 3) (error "again") :done))
(defun command-caller ()
  (declare (optimize (debug 2)))
  (list :caller (values (handle (command-leaf) (ask (k) (resume k 1))))))

(defun run-debugger-commands (commands thunk)
  (let* ((output (make-string-output-stream))
         (*debug-io* (make-two-way-stream (make-string-input-stream commands) output))
         (*error-output* output)
         (sb-ext:*invoke-debugger-hook* nil)
         (*debugger-hook* nil))
    (handler-bind ((error #'invoke-debugger))
      (values (funcall thunk) (get-output-stream-string output)))))

(with-test (:name :debugger-return-beneath-handler :skipped-on :interpreter)
  (let ((*command-count* 0))
    (assert (equal '(1 2)
                   (run-debugger-commands
                    (format nil "(setf sb-debug::*current-frame* (find-named-frame 'command-caller))~%return (list 1 2)~%")
                    #'command-caller)))
    (assert (= 1 *command-count*))))

(with-test (:name :debugger-restart-frame-beneath-handler :skipped-on :interpreter)
  (let ((*command-count* 0)
        (commands (format nil "(setf sb-debug::*current-frame* (find-named-frame 'command-caller))~%restart-frame~%")))
    ;; Two errors, each answered by restarting the caller.
    (assert (equal '(:caller :done)
                   (run-debugger-commands (concatenate 'string commands commands)
                                          #'command-caller)))
    (assert (= 3 *command-count*))))

;;; A printed backtrace with the implementation's frames shown.
(with-test (:name :print-backtrace-with-internal-frames)
  (let ((text (handle
                  (let ((sb-debug:*show-effect-internal-frames* t))
                    (with-output-to-string (s)
                      (sb-debug:print-backtrace :stream s :count 40)))
                (ask (k) (resume k 0)))))
    (assert (search "ENTER-HANDLER" text))
    (assert (search "%RUN-HANDLER" text))))

;;; A clause resumes its computation from inside another handler, and
;;; that handler's computation is left suspended in the middle of the
;;; resume. The first handler returns, but the computation it started
;;; now belongs to the suspended one and must stay intact until that is
;;; resumed or cancelled.
(defvar *borrow-events*)
(defvar *borrow-leak*)
(defun borrowed-drive ()
  (handle
      (unwind-protect
           (progn (perform 'ask)
                  (push (perform 'emit 1) *borrow-events*)
                  :body-done)
        (push :cleanup *borrow-events*))
    (ask (k)
      (prog1 (handle-shallow (list :inner (resume k :start))
               (emit (s x) (setf *borrow-leak* s) (list :suspended x)))
        (push :after-handler *borrow-events*)))))

(with-test (:name :handler-exit-under-suspended-driver)
  (release-leaked)
  (let ((parked (sb-effects::parked-resumption-count)))
    ;; Cancelled later: the cleanup runs then, not when the handler returns.
    (let ((*borrow-events* nil) (*borrow-leak* nil))
      (assert (equal '(:suspended 1) (borrowed-drive)))
      (assert (equal *borrow-events* '(:after-handler)))
      (assert (= (1+ parked) (sb-effects::parked-resumption-count)))
      (gc)
      (assert (eq :cancelled (cancel *borrow-leak*)))
      (assert (equal *borrow-events* '(:cleanup :after-handler))))
    ;; Resumed later: the computation finishes under its original deep
    ;; handler and its value returns to the RESUME that was driving it.
    (let ((*borrow-events* nil) (*borrow-leak* nil))
      (assert (equal '(:suspended 1) (borrowed-drive)))
      (gc)
      (assert (equal '(:inner :body-done)
                     (resume-with *borrow-leak* :reply)))
      (assert (equal *borrow-events* '(:cleanup :reply :after-handler))))
    ;; Many of them, left for thread exit to unwind. Each one takes
    ;; the computation it was driving with it.
    (let ((cleanups 0) (during nil))
      (sb-thread:join-thread
       (sb-thread:make-thread
        (lambda ()
          (dotimes (i 50)
            (handle
                (unwind-protect (progn (perform 'ask) (perform 'emit 1))
                  (incf cleanups))
              (ask (k)
                (handle-shallow (resume k :start)
                  (emit (s x) (declare (ignore x)) (list s))))))
          (setf during (list cleanups (sb-effects::parked-resumption-count))))))
      (assert (equal during '(0 50)))
      (assert (= cleanups 50)))
    (assert (= parked (sb-effects::parked-resumption-count)))))

;;; The same from inside another handler, whose stack is gone or reused
;;; by the time the suspended driver runs again.
(with-test (:name :handler-exit-under-suspended-driver-installer-gone)
  (release-leaked)
  (dolist (finish '(:cancel :resume))
    (let ((*borrow-events* nil) (*borrow-leak* nil))
      (assert (equal '(:suspended 1)
                     (handle (borrowed-drive) (:ask (k) (resume k)))))
      ;; A suspended computation now sits where the installer ran.
      (let ((others (loop repeat 3 collect (handle (perform 'ask) (ask (k) k)))))
        (ecase finish
          (:cancel (assert (eq :cancelled (cancel *borrow-leak*))))
          (:resume (assert (equal '(:inner :body-done)
                                  (resume-with *borrow-leak* :reply)))))
        (assert (eq :cleanup (first *borrow-events*)))
        (dolist (k others) (assert (eq :cancelled (cancel k)))))))
  ;; And when the installer's stack finds the thread's cache of empty
  ;; stacks full, so that its mapping is returned to the system.
  (let ((*borrow-events* nil) (*borrow-leak* nil))
    (handle (prog1 (borrowed-drive)
              (let ((others (loop repeat 40
                                  collect (handle (perform 'ask) (ask (k) k)))))
                (dolist (k others) (cancel k))))
      (:ask (k) (resume k)))
    (gc)
    (assert (eq :cancelled (cancel *borrow-leak*)))
    (assert (equal *borrow-events* '(:cleanup :after-handler))))
  (assert (zerop (sb-effects::parked-resumption-count))))

;;; Two drivers deep: the clause that resumes from inside a handler runs
;;; again under the first such driver, and only the second is left
;;; suspended. The first must leave the computation to it.
(with-test (:name :handler-exit-under-nested-suspended-drivers)
  (release-leaked)
  (dolist (finish '(:cancel :resume :backtrace))
    (let ((leak nil) (cleanups 0) (asks 0))
      (assert (eq :x
                  (handle (unwind-protect
                               (progn (perform 'ask) (perform 'ask)
                                      (list :body (perform 'emit 1)))
                            (incf cleanups))
                    (ask (k)
                      (incf asks)
                      (handle-shallow (resume k :start)
                        (emit (s x)
                          (declare (ignore x))
                          (setf leak s)
                          :x))))))
      (assert (= asks 2))
      (assert (zerop cleanups))
      (assert (= 1 (sb-effects::parked-resumption-count)))
      (gc)
      (ecase finish
        (:cancel (assert (eq :cancelled (cancel leak))))
        (:resume (assert (equal '(:body :reply) (resume-with leak :reply))))
        (:backtrace
         ;; The computation that performed is part of what LEAK continues.
         (assert (equal '(perform emit 1)
                        (first (sb-effects:list-resumption-backtrace leak))))
         (assert (eq :cancelled (cancel leak)))))
      (assert (= cleanups 1))
      (assert (zerop (sb-effects::parked-resumption-count))))))

;;; The handler form returns while one driver is still suspended in the
;;; middle of its computation, and the computation itself is suspended
;;; with a handle of its own. The handle and the suspended driver can
;;; then be used in either order.
(defvar *orphan-pause*)
(defvar *orphan-handle*)
(defvar *orphan-count*)
(defvar *orphan-cleanups*)
(defvar *orphan-nested*)
(defun orphan-clause (k)
  (case (incf *orphan-count*)
    (1 (handle-shallow (resume k)
         (:ask (p) (setf *orphan-pause* p) :paused)))
    (2 (prog1 (handle-shallow (resume k)
                (:ask (p) (declare (ignore p)) :unused))
         (perform :ask)))
    (3 (setf *orphan-handle* k) :parked)
    (4 (if *orphan-nested*
           ;; The suspended driver finishes inside this clause.
           (list (resume-with *orphan-pause* nil) *orphan-cleanups* (resume k))
           (list :four k)))
    (t (list :more k))))
(defun orphan-setup ()
  (setf *orphan-count* 0 *orphan-cleanups* 0 *orphan-nested* nil)
  (assert (eq :paused
              (handle (unwind-protect
                           (progn (dotimes (i 4) (perform 'ask)) :body-done)
                        (incf *orphan-cleanups*))
                (ask (k) (orphan-clause k)))))
  (assert (eq :suspended (sb-effects:resumption-state *orphan-handle*)))
  (assert (eq :suspended (sb-effects:resumption-state *orphan-pause*)))
  ;; Only the suspended driver is listed until it is done.
  (assert (eq *orphan-pause* (first (sb-effects:list-resumptions))))
  (assert (not (member *orphan-handle* (sb-effects:list-resumptions)))))

(with-test (:name :handler-exit-with-suspended-driver-and-handle)
  (release-leaked)
  ;; The handle first, then the driver, then the handle it returned.
  (orphan-setup)
  (destructuring-bind (tag k4) (resume *orphan-handle*)
    (assert (eq tag :four))
    (assert (eq :parked (resume-with *orphan-pause* nil)))
    (assert (zerop *orphan-cleanups*))
    (assert (equal (list k4) (sb-effects:list-resumptions)))
    (assert (eq :body-done (resume k4)))
    (assert (= 1 *orphan-cleanups*)))
  ;; The driver first.
  (orphan-setup)
  (assert (eq :parked (resume-with *orphan-pause* nil)))
  (assert (zerop *orphan-cleanups*))
  (assert (equal (list *orphan-handle*) (sb-effects:list-resumptions)))
  (destructuring-bind (tag k4) (resume *orphan-handle*)
    (assert (eq tag :four))
    (assert (eq :cancelled (cancel k4)))
    (assert (= 1 *orphan-cleanups*)))
  ;; The driver from inside the clause that the handle's resumer runs,
  ;; while that clause still has to resume.
  (orphan-setup)
  (setf *orphan-nested* t)
  (assert (equal '(:parked 0 :body-done) (resume *orphan-handle*)))
  (assert (= 1 *orphan-cleanups*))
  ;; The handle cancelled, then the driver.
  (orphan-setup)
  (assert (eq :cancelled (cancel *orphan-handle*)))
  (assert (= 1 *orphan-cleanups*))
  (assert (eq :parked (resume-with *orphan-pause* nil)))
  ;; Neither: thread exit unwinds both.
  (let ((during nil))
    (sb-thread:join-thread
     (sb-thread:make-thread
      (lambda ()
        (dotimes (i 20) (orphan-setup))
        (setf during (list *orphan-cleanups*
                           (sb-effects::parked-resumption-count))))))
    (assert (equal during '(0 20)))
    (assert (= 20 *orphan-cleanups*)))
  (assert (zerop (sb-effects::parked-resumption-count))))

;;; A clause may use a resumption that an inner RESUME returned to it,
;;; before the handler form has returned. The handler still owns the
;;; computation then.
(with-test (:name :resume-returned-resumption-inside-clause)
  (release-leaked)
  (let ((other (handle (perform 'ask) (ask (k) k)))
        (cleanups 0))
    (flet ((run (n)
             (handle (unwind-protect
                          (progn (dotimes (i n) (perform 'emit i)) :done)
                       (incf cleanups))
               (emit (k x)
                 (if (zerop x)
                     ;; Drive the rest from here, one step at a time.
                     (let ((step (resume k nil)))
                       (loop while (consp step)
                             do (assert (eq :suspended
                                            (sb-effects:resumption-state (second step))))
                                (setf step (resume (second step) nil)))
                       step)
                     (list x k))))))
      (dotimes (i 200)
        (assert (eq :done (run 4))))
      (assert (= cleanups 200))
      ;; Nothing else on the thread was disturbed.
      (assert (equal (list other) (sb-effects:list-resumptions)))
      ;; Left alone, the returned resumption is an ordinary suspended one.
      (let ((step (handle (progn (perform 'emit 0) (perform 'emit 1) :done)
                    (emit (k x)
                      (if (zerop x) (resume k nil) (list x k))))))
        (assert (equal 1 (first step)))
        (assert (= 2 (sb-effects::parked-resumption-count)))
        (assert (eq :done (resume (second step) nil))))
      ;; Refused in a critical section, and still usable afterwards.
      (assert (eq :done
                  (handle (progn (perform 'emit 0) (perform 'emit 1) :done)
                    (emit (k x)
                      (if (zerop x)
                          (let ((next (second (resume k nil))))
                            (assert-error (sb-sys:without-interrupts (resume next nil))
                                          sb-effects:effect-barrier)
                            (assert (eq :suspended (sb-effects:resumption-state next)))
                            (resume next nil))
                          (list x k))))))
      ;; Cancelled or dropped inside the clause.
      (assert (eq :cancelled
                  (handle (progn (perform 'emit 0) (perform 'emit 1) :done)
                    (emit (k x)
                      (if (zerop x) (cancel (second (resume k nil))) (list x k))))))
      (assert (eq :cancelled (cancel other)))
      (assert (zerop (sb-effects::parked-resumption-count))))))

;;; An ignored resumption leaves its computation suspended. Compiled
;;; code that provably keeps the resumption to itself releases the
;;; computation when the clause returns, so that the common case of an
;;; effect used as an exception costs no stack until thread exit.
(with-test (:name :ignored-resumption-released-when-compiled :skipped-on :interpreter)
  (release-leaked)
  (let ((count 0))
    (dotimes (i 100)
      (assert (eq :aborted
                  (handle (unwind-protect (progn (perform 'ask) (error "Resumed"))
                            (incf count))
                    (ask (k) (declare (ignore k)) :aborted)))))
    (assert (= count 100))
    (assert (zerop (sb-effects::parked-resumption-count)))))

;;; Under either evaluator a program may ignore resumptions freely. The
;;; computations stay suspended, do no harm, and are unwound with their
;;; cleanups when the thread exits.
(with-test (:name :ignored-resumptions-unwound-at-thread-exit)
  (let ((count 0) (suspended nil))
    (sb-thread:join-thread
     (sb-thread:make-thread
      (lambda ()
        (dotimes (i 200)
          (let ((clause (eval '(lambda (k) (declare (ignore k)) :aborted))))
            (assert (eq :aborted
                        (handle (unwind-protect (progn (perform 'ask) (error "Resumed"))
                                  (incf count))
                          (ask (k) (funcall clause k)))))))
        (gc)
        (setf suspended (sb-effects::parked-resumption-count)))))
    ;; The clause hides the resumption from the compiler, so nothing
    ;; was released early.
    (assert (= suspended 200))
    (assert (= count 200))))

;;; Where a suspended computation stopped.
(deffect sb-pause ())
(declaim (notinline sb-walk sb-producer sb-generator sb-step sb-task sb-names))
(defun sb-walk (tree)
  (declare (optimize (debug 2)))
  (if (consp tree)
      (progn (sb-walk (car tree)) (sb-walk (cdr tree)))
      (when tree (perform 'emit tree))))
(defun sb-producer (tree)
  (declare (optimize (debug 2)))
  (sb-walk tree)
  :done)
(defun sb-generator (tree)
  (nth-value 1 (handle (sb-producer tree) (emit (k item) (values item k)))))
(defun sb-names (k &rest keys)
  (mapcar #'car (apply #'sb-effects:list-resumption-backtrace k keys)))

(with-test (:name :suspended-backtrace-generator :skipped-on :interpreter)
  (let ((k (sb-generator '((1 2) 3))))
    ;; The operation and its argument come first, then the callers, and
    ;; nothing of the function that installed the handler.
    (assert (equal '((perform emit 1) (sb-walk (1 2)) (sb-walk ((1 2) 3))
                     (sb-producer ((1 2) 3)))
                   (sb-effects:list-resumption-backtrace k)))
    (assert (equal '(sb-walk sb-walk) (sb-names k :start 1 :count 2)))
    ;; Collections move the arguments but not the frames.
    (gc :full t)
    (assert (equal '((perform emit 1) (sb-walk (1 2)) (sb-walk ((1 2) 3))
                     (sb-producer ((1 2) 3)))
                   (sb-effects:list-resumption-backtrace k)))
    ;; Suspended again elsewhere, the backtrace shows the new place.
    (multiple-value-bind (item next) (resume k nil)
      (assert (eql item 2))
      (assert (null (sb-effects:list-resumption-backtrace k)))
      ;; SB-WALK calls itself on the rest of a list in tail position.
      (assert (equal '((perform emit 2) (sb-walk (2)) (sb-walk ((1 2) 3))
                       (sb-producer ((1 2) 3)))
                     (sb-effects:list-resumption-backtrace next)))
      (let ((text (with-output-to-string (s)
                    (sb-effects:print-resumption-backtrace next :stream s))))
        (assert (search "0: (PERFORM EMIT 2)" text))
        (assert (search "3: (SB-PRODUCER ((1 2) 3))" text)))
      (let ((text (with-output-to-string (s) (describe next s))))
        (assert (search "Suspended in:" text))
        (assert (search "(PERFORM EMIT 2)" text)))
      ;; With the implementation's frames.
      (let ((sb-debug:*show-effect-internal-frames* t))
        (let ((names (sb-names next)))
          (assert (member 'sb-effects::request-effect names))
          (assert (member 'sb-effects::enter-handler names))
          (assert (member 'sb-producer names))))
      (assert (eq :cancelled (cancel next))))))

;;; A task suspended inside its own handler spans two stacks.
(defun sb-step (n)
  (declare (optimize (debug 2)))
  (list n (perform 'sb-pause)))
(defun sb-task ()
  (declare (optimize (debug 2)))
  (list :task (handle (sb-step 7) (ask (k) (resume k 1)))))

(defun sb-forwarding-resume (k)
  (declare (optimize (debug 2)))
  (list :resumed (resume k nil)))

(with-test (:name :suspended-backtrace-nested-stacks :skipped-on :interpreter)
  (release-leaked)
  (let ((k (handle (sb-task) (sb-pause (k) k))))
    (assert (equal '((perform sb-pause) (sb-step 7) (sb-task))
                   (sb-effects:list-resumption-backtrace k)))
    (assert (equal '(:task (7 :go)) (resume k :go))))
  ;; Three levels, and a resumption driven from inside another handler.
  (let ((k (handle (list (handle (list (handle (sb-step 1)
                                         (ask (k) (resume k 1))))
                           (emit (k x) (resume k x))))
             (sb-pause (k) k))))
    ;; All three stacks, innermost first. The two outer ones show only
    ;; the anonymous functions of this test.
    (let ((names (sb-names k)))
      (assert (equal '(perform sb-step) (subseq names 0 2)))
      (assert (= 4 (length names)))
      (assert (notany #'symbolp (cddr names))))
    (assert (equal '(((1 :x))) (resume k :x))))
  ;; Forwarded by a RESUME inside a clause, not by the handler form.
  (let ((k (handle (list :outer
                         (handle (progn (perform 'ask) (sb-step 2))
                           (ask (k) (sb-forwarding-resume k))))
             (sb-pause (k) k))))
    (assert (equal '(perform sb-step sb-forwarding-resume)
                   (subseq (sb-names k) 0 3)))
    (gc)
    (assert (equal '(:outer (:resumed (2 :y))) (resume k :y))))
  ;; A computation that outlived its handler under a suspended driver.
  (let ((*borrow-events* nil) (*borrow-leak* nil))
    (borrowed-drive)
    (assert (equal '(perform emit 1)
                   (first (sb-effects:list-resumption-backtrace *borrow-leak*))))
    (assert (eq :cancelled (cancel *borrow-leak*))))
  (let* ((inner (sb-generator '(1 2)))
         (k (handle (list (handle (sb-step (resume inner nil))
                            (emit (k x) (declare (ignore k)) x)))
              (sb-pause (k) k))))
    (assert (equal '(perform sb-step) (subseq (sb-names k) 0 2)))
    (release-leaked))
  (assert (zerop (sb-effects::parked-resumption-count))))

(with-test (:name :suspended-backtrace-in-clause :skipped-on :interpreter)
  (assert (equal '(perform sb-walk sb-producer)
                 (handle (sb-producer '(a))
                   (emit (k item)
                     (declare (ignore item))
                     (prog1 (sb-names k) (cancel k)))))))

(with-test (:name :suspended-backtrace-many :skipped-on :interpreter)
  (release-leaked)
  (let ((tasks (loop for i below 1000 collect (sb-generator (list i (1+ i))))))
    (dotimes (round 3)
      (loop for k in tasks
            for i from 0
            do (assert (equal `((perform emit ,i) (sb-walk (,i ,(1+ i)))
                                (sb-producer (,i ,(1+ i))))
                              (sb-effects:list-resumption-backtrace k)))))
    ;; Looking changes nothing.
    (assert (= 1000 (sb-effects::parked-resumption-count)))
    (assert (every (lambda (k) (eq :suspended (sb-effects:resumption-state k))) tasks))
    (dolist (k tasks) (cancel k))
    (assert (zerop (sb-effects::parked-resumption-count)))))

;;; The rules hold under either evaluator.
(with-test (:name :suspended-backtrace-rules)
  (let* ((k (nth-value 1 (handle (loop (perform 'emit 1))
                           (emit (k item) (values item k)))))
         (frames 0))
    ;; The frames exist only during the walk, and the computation
    ;; cannot be resumed or cancelled from inside it.
    (sb-effects:map-resumption-backtrace
     (lambda (frame)
       (assert (typep frame 'sb-di:frame))
       (incf frames)
       (assert-error (cancel k) sb-effects:effect-barrier)
       (assert-error (resume k nil) sb-effects:effect-barrier))
     k)
    (assert (plusp frames))
    (assert (eq :suspended (sb-effects:resumption-state k)))
    ;; A suspended frame is not a target for the debugger's RETURN.
    (sb-effects:map-resumption-backtrace
     (lambda (frame)
       (assert-error (sb-debug:unwind-to-frame-and-call frame (lambda () :no))
                     control-error))
     k :count 2)
    ;; Only the owner may look.
    (assert (eq :refused
                (sb-thread:join-thread
                 (sb-thread:make-thread
                  (lambda ()
                    (handler-case (sb-effects:list-resumption-backtrace k)
                      (sb-effects:wrong-resumption-thread () :refused)))))))
    (assert-error (sb-effects:list-resumption-backtrace :not-a-resumption) type-error)
    ;; A consumed resumption has no frames.
    (assert (eq :cancelled (cancel k)))
    (assert (null (sb-effects:list-resumption-backtrace k)))
    (assert (null (sb-effects:map-resumption-backtrace #'identity k)))
    (assert (search "not suspended"
                    (with-output-to-string (s)
                      (sb-effects:print-resumption-backtrace k :stream s))))
    (assert (not (search "Suspended in:" (with-output-to-string (s) (describe k s)))))))
