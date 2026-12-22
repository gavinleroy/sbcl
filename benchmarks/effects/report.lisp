;;;; Recompute all tables from the raw trial records without rerunning SBCL.
(in-package :cl-user)
(defparameter *pairs* (parse-integer (third *posix-argv*)))
(defparameter *data*
  (with-open-file (in (second *posix-argv*))
    (let ((*read-eval* nil))
      (loop for row = (read in nil) while row collect row))))

;; Each key must have exactly one entry per process, in trial order.
(defun rows (kind name parameter &optional pause)
  (let ((rows (loop for row in *data*
                    when (and (eq kind (second row)) (eq name (third row))
                              (= parameter (fourth row))
                              (or (not pause) (eq pause (fifth row))))
                      collect row))
        (reps (if (member pause '(:young :full)) 5 1)))
    (assert (= (length rows) (* reps *pairs*)))
    (loop for row in rows for i from 0
          do (assert (= (first row) (1+ (floor i reps)))))
    rows))

;; Linear interpolation between adjacent order statistics.
(defun quantile (xs q)
  (let* ((sorted (sort (copy-list xs) #'<))
         (rank (* q (1- (length xs))))
         (lo (nth (floor rank) sorted))
         (hi (nth (ceiling rank) sorted)))
    (+ lo (* (- rank (floor rank)) (- hi lo)))))

(defun median (xs) (quantile xs 1/2))
(defun column (rows index) (median (mapcar (lambda (r) (nth index r)) rows)))
(defun rates (rows index)
  (mapcar (lambda (row) (/ (nth index row) (fifth row))) rows))

(defun changes (before after)
  (mapcar (lambda (a b) (* 100 (1- (/ b a)))) before after))

(defun change-summary (xs)
  (flet ((percent (q) (/ (round (* 10 (quantile xs q))) 10)))
    (format nil "~,1F% [~,1F, ~,1F]" (percent 1/2) (percent 1/4) (percent 3/4))))

(defun timing-keys (kind)
  (remove-duplicates (loop for (trial mode name n) in *data*
                           when (and (= trial 1) (eq mode kind)) collect (list name n))
                     :test #'equal))

(format t "# Native effect measurements~%~%~D paired trials. Times include GC. ~
Changes are medians of within-pair percentages. Brackets show the 25th ~
and 75th percentiles.~%~%" *pairs*)
(format t "## Ordinary Lisp~%~%| Workload | Off ns/op | On ns/op | Change [IQR] | Off B/op | On B/op |~%~
           |---|---:|---:|---:|---:|---:|~%")
(loop for (name n) in (timing-keys :disabled) do
  (let* ((off (rows :disabled name n)) (on (rows :enabled name n))
         (x (rates off 5)) (y (rates on 5))
         (delta (changes x y)))
    (assert (equal (mapcar #'fifth off) (mapcar #'fifth on)))
    (format t "| ~(~A~) | ~,3F | ~,3F | ~A | ~,1F | ~,1F |~%"
            name (median x) (median y) (change-summary delta)
            (median (rates off 6)) (median (rates on 6)))))

(format t "~%## Handler lifetimes and repeated operations~%~%~
           | Workload | Parameter | Shallow ns/op [IQR] | Deep ns/op [IQR] | Shallow vs deep | Shallow B/op | Deep B/op |~%~
           |---|---:|---:|---:|---:|---:|---:|~%")
(loop for (name n) in (timing-keys :shallow) do
  (let ((shallow (rows :shallow name n)) (deep (rows :deep name n)))
    (format t "| ~(~A~) | ~D |" name n)
    (dolist (data (list shallow deep))
      (let ((x (rates data 5)))
        (format t " ~:D [~:D, ~:D] |" (round (median x))
                (round (quantile x 1/4)) (round (quantile x 3/4)))))
    (format t " ~A | ~,1F | ~,1F |~%"
            (change-summary (changes (rates deep 5) (rates shallow 5)))
            (median (rates shallow 6)) (median (rates deep 6)))))

(format t "~%## Delayed handoff, oldest first~%~%~
           | Mode | Batch | Capture ns/op | Resume ns/op |~%|---|---:|---:|---:|~%")
(dolist (mode '(:shallow :deep))
  (dolist (n '(1 8 32))
    (let ((data (rows :queue mode n)))
      (format t "| ~(~A~) | ~D | ~:D | ~:D |~%"
              mode n (round (median (rates data 5))) (round (median (rates data 6)))))))

(format t "~%## Memory changes from each pre-capture baseline~%~%~
           | Mode | Parked | Virtual KiB | Initial RSS KiB | Collected RSS KiB | Heap B | After virtual KiB | After RSS KiB | After heap B |~%~
           |---|---:|---:|---:|---:|---:|---:|---:|---:|~%")
(dolist (mode '(:shallow :deep))
  (dolist (n '(0 1 8 32))
    (let ((data (rows :memory mode n)))
      (format t "| ~(~A~) | ~D |" mode n)
      (loop for i from 4 to 10 do
        (format t " ~:D |" (round (column data i) (if (member i '(7 10)) 1 1024))))
      (terpri))))

(format t "~%## Collector pauses in microseconds~%~%~
           | Mode | Parked | First young | Later young | Full |~%|---|---:|---:|---:|---:|~%")
(dolist (mode '(:shallow :deep))
  (dolist (n '(0 1 8 32))
    (format t "| ~(~A~) | ~D |" mode n)
    (dolist (kind '(:first :young :full))
      (let* ((xs (rows :pause mode n kind))
             (reps (/ (length xs) *pairs*))
             (times (loop for i from 0 below (length xs) by reps
                          collect (column (subseq xs i (+ i reps)) 6))))
        (format t " ~,1F |" (median times))))
    (terpri)))

(format t "~%## Tail resumption depth at the final clause~%~%~
           | Mode | Requests | Driver entries | Inactive segments | Parent control B | Parent binding B |~%~
           |---|---:|---:|---:|---:|---:|~%")
(dolist (mode '(:shallow :deep))
  (dolist (n '(1 8 32 128 512))
    (let ((data (rows :tail mode n)))
      (format t "| ~(~A~) | ~D | ~D | ~D | ~:D | ~:D |~%"
              mode n (column data 4) (column data 5) (column data 6) (column data 7)))))
