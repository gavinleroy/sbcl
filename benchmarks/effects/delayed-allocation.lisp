;;;; Run in a fresh ARM64 Darwin effects-enabled process. Count the
;;;; unfinished allocation regions too, separately from the timing run.
(in-package :cl-user)
(declaim (optimize (speed 3) (safety 2) (debug 1)))
(import '(sb-effects::deffect sb-effects::perform sb-effects::handle
          sb-effects::handle-shallow sb-effects::resume sb-effects::resume-with
          sb-effects::cancel sb-effects::parked-resumption-count))

(deffect ask ())
(defparameter *boundary-cache* (find-symbol "*CACHED-BOUNDARY*" "SB-EFFECTS"))
(declaim (notinline capture))
(defun capture (mode)
  (ecase mode
    (:deep (handle (perform 'ask) (ask (k) k)))
    (:shallow (handle-shallow (perform 'ask) (ask (k) k)))))

;; GET-BYTES-CONSED accounts for a region on closure. On this target
;; struct alloc_region is {free, end, start}, with zero start if closed.
;; Take the difference of two snapshots without any intervening GC.
(defun allocation-snapshot ()
  (sb-sys:without-gcing
    (let ((thread (sb-thread::current-thread-sap)))
      (flet ((used (slot)
               (let* ((base (* slot sb-vm:n-word-bytes))
                      (start (sb-sys:sap-ref-word thread (+ base (* 2 sb-vm:n-word-bytes)))))
                 (if (zerop start) 0 (- (sb-sys:sap-ref-word thread base) start)))))
        (+ (get-bytes-consed)
           (used sb-vm::thread-cons-tlab-slot)
           (used sb-vm::thread-boxed-tlab-slot)
           (used sb-vm::thread-mixed-tlab-slot))))))

(defun batch (mode action handles n)
  (dotimes (j n)
    ;; Drop only the Lisp spare(s). Widths above one also force fresh
    ;; native mappings because the thread caches at most one stack.
    (when (and *boundary-cache* (member action '(:cold :cold-cancel)))
      (setf (symbol-value *boundary-cache*) nil))
    (dotimes (i (length handles))
      (setf (svref handles i) (capture mode)))
    (dotimes (i (length handles))
      (let ((k (shiftf (svref handles i) nil)))
        (if (member action '(:cancel :cold-cancel))
            (assert (eq :cancelled (cancel k)))
            (assert (= i (if (eq mode :deep) (resume k i) (resume-with k i)))))))
    (assert (zerop (parked-resumption-count)))))

(format t "mode action simultaneous handlers total-bytes B/handler~%")
(dolist (mode '(:shallow :deep))
  (dolist (width '(1 8 32))
    (let ((handles (make-array width)) (n 8192))
      (dolist (action '(:cold :cold-cancel :resume :cancel))
        (batch mode action handles 2)
        (gc :full t)
        (let ((epoch sb-kernel::*gc-epoch*) (before (allocation-snapshot)))
          (batch mode action handles (/ n width))
          (let ((bytes (- (allocation-snapshot) before)))
            (assert (eq epoch sb-kernel::*gc-epoch*))
            (format t "~A ~A ~D ~D ~D ~,3F~%" mode action width n bytes (/ bytes n))))))))
