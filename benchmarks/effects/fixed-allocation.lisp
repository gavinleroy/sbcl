;;;; Run as a script in a fresh effects-enabled process. Compare the
;;;; same handler with a warm or empty Lisp cache, leaving the native
;;;; mapping cache alone. Older builds may lack either Lisp cache.
(in-package :cl-user)
(declaim (optimize (speed 3) (safety 1) (debug 1)))
(import '(sb-effects::deffect sb-effects::perform sb-effects::handle
          sb-effects::handle-shallow sb-effects::resume sb-effects::resume-with
          sb-effects::parked-resumption-count))

(deffect ask ())
(deffect other ())
(defparameter *cache* (find-symbol "*CACHED-BOUNDARY*" "SB-EFFECTS"))
(defparameter *tables* (find-symbol "*CACHED-CLAUSE-TABLE*" "SB-EFFECTS"))

(declaim (notinline handoff))
(defun handoff (mode)
  (ecase mode
    (:deep (handle (perform 'ask) (ask (k) k)))
    (:shallow (handle-shallow (perform 'ask) (ask (k) k)))))

(declaim (notinline handoff-two))
(defun handoff-two (mode)
  (ecase mode
    (:deep (handle (progn (perform 'ask) (perform 'other))
             (ask (k) k) (other (k) (resume k 1))))
    (:shallow (handle-shallow (progn (perform 'ask) (perform 'other))
                (ask (k) k) (other (k) (resume-with k 2))))))

(defun one-handler (mode path)
  (ecase path
    ((:warm :cold)
     (ecase mode
       (:deep (handle 1 (ask (k) (resume k 1))))
       (:shallow (handle-shallow 1 (ask (k) (resume-with k 1))))))
    (:immediate
     (ecase mode
       (:deep (handle (perform 'ask) (ask (k) (resume k 1))))
       (:shallow (handle-shallow (perform 'ask) (ask (k) (resume-with k 1))))))
    ((:two-clauses :cold-table)
     (ecase mode
       (:deep (handle 1 (ask (k) (resume k 1)) (other (k) (resume k 2))))
       (:shallow (handle-shallow 1 (ask (k) (resume-with k 1))
                                   (other (k) (resume-with k 2))))))
    (:delayed-table
     (let ((k (handoff-two mode)))
       (ecase mode
         (:deep (resume k nil))
         (:shallow (resume-with k nil
                     (ask (next) (resume-with next 2))
                     (other (next) (resume-with next 1)))))))
    (:delayed
     (let ((k (handoff mode)))
       (ecase mode
         (:deep (resume k 1))
         (:shallow (resume-with k 1)))))))

(defun batch (mode path n)
  (dotimes (i n)
    (when (and (eq path :cold) *cache*)
      (setf (symbol-value *cache*) nil))
    (when (and (eq path :cold-table) *tables*)
      (setf (symbol-value *tables*) nil))
    (assert (= 1 (one-handler mode path))))
  (assert (zerop (parked-resumption-count))))

(format t "mode path handlers total-bytes B/handler~%")
(dolist (mode '(:shallow :deep))
  (dolist (path '(:warm :cold :immediate :two-clauses :cold-table :delayed :delayed-table))
    (batch mode path 32)
    (gc :full t)
    (let ((n 16384) (before (get-bytes-consed)))
      (batch mode path n)
      (let ((bytes (- (get-bytes-consed) before)))
        (format t "~A ~A ~D ~D ~,3F~%" mode path n bytes (/ bytes n))))))
