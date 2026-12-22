;;;; Hold the number of handler lifetimes fixed while increasing the
;;;; request count. Large batches reduce GET-BYTES-CONSED rounding.
(in-package :cl-user)
(declaim (optimize (speed 3) (safety 1) (debug 1)))
(import '(sb-effects::deffect sb-effects::perform sb-effects::handle
          sb-effects::handle-shallow sb-effects::resume sb-effects::resume-with))

(deffect ask ())

(defun requests (n)
  (loop repeat n sum (perform 'ask)))

(defun deep (n)
  (handle (requests n) (ask (k) (resume k 1))))

;; Match the global call at the beginning of the timed shallow stream.
(defun replace-ask (k)
  (resume-with k 1 (ask (next) (replace-ask next))))

(defun shallow (n)
  (handle-shallow (requests n) (ask (k) (replace-ask k))))

(defun local-shallow (n)
  (labels ((clause (k)
             (resume-with k 1 (ask (next) (clause next)))))
    (handle-shallow (requests n) (ask (k) (clause k)))))

(defun batch (fn requests count)
  (dotimes (i count)
    (assert (= requests (funcall fn requests))))
  (assert (zerop (sb-effects::parked-resumption-count))))

(format t "mode requests handlers total-bytes B/handler B/op~%")
(dolist (fn '(deep shallow local-shallow))
  (dolist (n '(1 8 128))
    (batch fn n 32)
    (gc :full t)
    (let ((count 16384) (before (get-bytes-consed)))
      (batch fn n count)
      (let ((bytes (- (get-bytes-consed) before)))
        (format t "~A ~D ~D ~D ~,3F ~,4F~%" fn n count bytes
                (/ bytes count) (/ bytes count n))))))
