#-sb-thread (invoke-restart 'run-tests::skip-file)

#+(and arm64 darwin gencgc)
(progn
  (declaim (notinline make-register-test-state))
  (defun make-register-test-state ()
    (let ((root (cons :live :register)))
      (vector root (make-weak-pointer root) nil)))

  ;; Keep ROOT live across the interrupt without making a call that spills it.
  (defun hold-register-root (state)
    (declare (simple-vector state) (optimize speed (debug 0)))
    (let ((root (svref state 0)))
      (setf (svref state 0) nil)
      (loop (sb-thread:barrier (:read))
            (when (svref state 2) (return)))
      (test-util:opaque-identity root)
      nil))

  (with-test (:name :mark-interrupted-register :skipped-on :interpreter)
    (let* ((state (make-register-test-state))
           (worker (sb-thread:make-thread (lambda () (hold-register-root state)))))
      (unwind-protect
           (progn
             (assert (sb-ext:wait-for (null (svref state 0)) :timeout 10))
             (gc :gen (1+ sb-vm:+pseudo-static-generation+))
             (assert (weak-pointer-value (svref state 1))))
        (setf (svref state 2) t)
        (sb-thread:join-thread worker)))))

(with-test (:name (:two-threads-running-gc)
                  )
  (let (a-done b-done)
    (make-join-thread (lambda ()
                        (dotimes (i 100)
                          (sb-ext:gc) (princ "\\") (force-output))
                        (setf a-done t)))
    (make-join-thread (lambda ()
                        (dotimes (i 25)
                          (sb-ext:gc :full t)
                          (princ "/") (force-output))
                        (setf b-done t)))
    (loop
      (when (and a-done b-done) (return))
      (sleep 1))))

(defun waste (&optional (n 1000))
  (loop repeat n do (test-util:opaque-identity (make-string 16384))))

(compile 'waste)

(with-test (:name (:one-thread-runs-gc-while-other-conses))
  (loop for i below 100 do
        (princ "!")
        (force-output)
        (make-join-thread
         #'(lambda ()
             (waste)))
        (waste)
        (sb-ext:gc)))

(defparameter *aaa* nil)
(with-test (:name (:one-thread-runs-gc-while-other-conses :again))
  (loop for i below 100 do
        (princ "!")
        (force-output)
        (make-join-thread
         #'(lambda ()
             (let ((*aaa* (waste)))
               (waste))))
        (let ((*aaa* (waste)))
          (waste))
        (sb-ext:gc)))
