;;;; GC roots on inactive stacks

(in-package :cl-user)

#+sb-effects
(progn
  (defun segment-offset (name)
    (let ((layout (sb-vm:primitive-object 'sb-vm::stack-segment)))
      (* sb-vm:n-word-bytes
         (sb-vm:slot-offset (find name (sb-vm:primitive-object-slots layout)
                                  :key #'sb-vm:slot-name)))))

  (defun segment-address (segment name)
    (sb-sys:sap-int (sb-sys:sap-ref-sap segment (segment-offset name))))

  ;; Lay out the descriptor, two ARM64 frames, a boxed slot, an unused word
  ;; and a binding in nonmoving memory. Only the thread's list links this
  ;; storage into the root set. No actual stack switching is involved.
  (defun call-with-inactive-stack (function)
    (let* ((word sb-vm:n-word-bytes)
           (thread (sb-thread::current-thread-sap))
           (head (* word sb-vm::thread-inactive-stacks-slot))
           (previous (sb-sys:sap-ref-sap thread head))
           (layout (sb-vm:primitive-object 'sb-vm::stack-segment))
           (size (sb-vm:primitive-object-length layout))
           (storage (sb-alien:make-alien sb-alien:word (+ size 8)))
           (segment (sb-alien:alien-sap storage))
           (control (sb-sys:sap+ segment (* word size)))
           (frame (sb-sys:sap+ control (* word 2)))
           (slots (sb-sys:sap+ control (* word 4)))
           (binding (sb-sys:sap+ control (* word 6))))
      (unwind-protect
           (flet ((field (name value)
                    (setf (sb-sys:sap-ref-sap segment (segment-offset name)) value)))
             (dotimes (i 8)
               (setf (sb-sys:sap-ref-word control (* word i)) 0))
             (setf (sb-sys:sap-ref-sap frame 0) control
                   (sb-sys:sap-ref-word binding word)
                   (sb-kernel:symbol-tls-index '*package*))
             (field 'sb-vm::next previous)
             (field 'sb-vm::control-start control)
             (field 'sb-vm::control-end (sb-sys:sap+ slots word))
             (field 'sb-vm::scrub-end (sb-sys:int-sap 0))
             (field 'sb-vm::cfp frame)
             (field 'sb-vm::binding-start binding)
             (field 'sb-vm::binding-end (sb-sys:sap+ binding (* word 2)))
             (setf (sb-sys:sap-ref-sap thread head) segment)
             (funcall function slots binding frame))
        (setf (sb-sys:sap-ref-sap thread head) previous)
        (sb-alien:free-alien storage))))

  ;; Return no strong reference to the freshly allocated object. Compare
  ;; raw addresses before dereferencing what could be a stale root.
  (declaim (notinline install-stack-root check-stack-root))
  (defun install-stack-root (slot)
    (let ((object (cons :stack :root)))
      (setf (sb-sys:sap-ref-lispobj slot 0) object)
      (values (make-weak-pointer object)
              (sb-kernel:get-lisp-obj-address object))))

  (defun check-stack-root (slot weak &optional old-address)
    (let ((object (weak-pointer-value weak)))
      (assert object)
      (when old-address
        (assert (/= (sb-kernel:get-lisp-obj-address object) old-address)))
      (assert (= (sb-sys:sap-ref-word slot 0)
                 (sb-kernel:get-lisp-obj-address object)))
      (assert (equal object '(:stack . :root)))))

  (with-test (:name :inactive-stack-moving-roots)
    (multiple-value-bind (first second)
        (call-with-inactive-stack
         (lambda (slots binding frame)
           (declare (ignore binding frame))
           (call-with-inactive-stack
            (lambda (other-slots other-binding other-frame)
              (declare (ignore other-slots other-frame))
              (multiple-value-bind (a old-a) (install-stack-root slots)
                (multiple-value-bind (b old-b) (install-stack-root other-binding)
                  (sb-sys:scrub-control-stack)
                  (gc :gen 0)
                  (check-stack-root slots a old-a)
                  (check-stack-root other-binding b old-b)
                  (gc :gen (1+ sb-vm:+pseudo-static-generation+)) ; mark only
                  (check-stack-root slots a)
                  (check-stack-root other-binding b)
                  (gc :full t)
                  (check-stack-root slots a)
                  (check-stack-root other-binding b)
                  (values a b)))))))
      (sb-sys:scrub-control-stack)
      (gc :full t)
      (assert (not (weak-pointer-value first)))
      (assert (not (weak-pointer-value second)))))

  (with-test (:name :inactive-stack-live-ranges)
    (call-with-inactive-stack
     (lambda (slots binding frame)
       (declare (ignore frame))
       (let ((live (install-stack-root binding))
             (dead (install-stack-root (sb-sys:sap+ slots sb-vm:n-word-bytes))))
         (sb-sys:scrub-control-stack)
         (symbol-macrolet ((verify (sb-alien:extern-alien "pre_verify_gen_0" sb-alien:int)))
           (let ((old verify))
             (unwind-protect
                  (progn (setf verify 1) (gc :gen 0))
               (setf verify old))))
         (assert (not (weak-pointer-value dead)))
         (let ((root (second (first (search-roots live :criterion :static :print nil)))))
           (assert (equal (rest root) '(*package* nil))))))))

  (with-test (:name :inactive-stack-one-word-scrub)
    ;; There are no whole pages between the live slot and the binding.
    ;; Rounding outwards here would destroy both roots.
    (call-with-inactive-stack
     (lambda (slots binding frame)
       (declare (ignore frame))
       (let ((segment (sb-vm::current-thread-offset-sap sb-vm::thread-inactive-stacks-slot))
             (live (install-stack-root slots))
             (bound (install-stack-root binding))
             (unused (sb-sys:sap+ slots sb-vm:n-word-bytes)))
         (setf (sb-sys:sap-ref-word unused 0) 42
               (sb-sys:sap-ref-sap segment (segment-offset 'sb-vm::scrub-end)) binding)
         (gc :gen 0)
         (assert (zerop (sb-sys:sap-ref-word unused 0)))
         (assert (zerop (segment-address segment 'sb-vm::scrub-end)))
         (check-stack-root slots live)
         (check-stack-root binding bound)))))

  (with-test (:name :inactive-stack-other-thread)
    (call-with-inactive-stack
     (lambda (slots binding frame)
       (declare (ignore binding frame))
       (multiple-value-bind (weak address) (install-stack-root slots)
         (sb-thread:join-thread (sb-thread:make-thread (lambda () (gc :gen 0))))
         (check-stack-root slots weak address)
         (assert (search-roots weak :criterion :static :print nil))))))

  (with-test (:name :inactive-stack-core-save)
    (call-with-inactive-stack
     (lambda (slots binding frame)
       (declare (ignore slots binding frame))
       ;; Fail safely if the early check is ever removed.
       (let ((hooks *save-hooks*))
         (unwind-protect
              (progn
                (setf *save-hooks* (list (lambda () (throw 'saving nil))))
                (assert (catch 'saving
                          (handler-case (save-lisp-and-die "inactive-stack.core")
                            (simple-error (e)
                              (search "inactive stacks" (princ-to-string e)))))))
           (setf *save-hooks* hooks))))))

  ;; The untagged return address is the only reference to this code.
  (declaim (notinline install-return-pc))
  (defun install-return-pc (frame)
    (let* ((fun (compile nil '(lambda (x) (+ x 71))))
           (weak (make-weak-pointer fun)))
      (sb-sys:without-gcing
        (let ((address (sb-kernel:get-lisp-obj-address fun)))
          (setf (sb-sys:sap-ref-word frame sb-vm:n-word-bytes)
                (+ (- address sb-vm:fun-pointer-lowtag)
                   (* sb-vm:simple-fun-insts-offset sb-vm:n-word-bytes) 4))
          (values weak address)))))

  (with-test (:name :inactive-stack-return-pc)
    (call-with-inactive-stack
     (lambda (slots binding frame)
       (declare (ignore slots binding))
       (multiple-value-bind (weak address) (install-return-pc frame)
         (sb-sys:scrub-control-stack)
         (gc :gen 0)
         (gc :gen (1+ sb-vm:+pseudo-static-generation+))
         (let ((fun (weak-pointer-value weak)))
           (assert fun)
           (assert (= address (sb-kernel:get-lisp-obj-address fun)))
           (assert (= 72 (funcall fun 1)))))))))

;;; Real ARM64 stack segments. No operation is performed, so both modes
;;; have the same behavior on entry and normal return.
#+sb-effects
(progn
  (defun segment-bounds ()
    (flet ((thread-address (index)
             (sb-sys:sap-int (sb-vm::current-thread-offset-sap index))))
      (list (sb-kernel:get-lisp-obj-address sb-vm:*control-stack-start*)
            (sb-kernel:get-lisp-obj-address sb-vm:*control-stack-end*)
            (thread-address sb-vm::thread-binding-stack-start-slot)
            (thread-address sb-vm::thread-alien-stack-start-slot)
            (thread-address sb-vm::thread-alien-stack-pointer-slot)
            (thread-address sb-vm::thread-inactive-stacks-slot))))

  (defun check-child-stack (parent mode)
    (destructuring-bind (control limit bindings native top parked) (segment-bounds)
      (assert (eq mode sb-thread::*stack-segment-mode*))
      (assert (/= control (first parent)))
      (assert (/= bindings (third parent)))
      (assert (/= native (fourth parent)))
      (assert (and (plusp parked) (/= parked (sixth parent))))
      (assert (< control (sb-sys:sap-int (sb-kernel:control-stack-pointer-sap)) limit))
      (assert (< bindings (sb-sys:sap-int (sb-kernel:binding-stack-pointer-sap)) native))
      ;; WITH-ALIEN allocates this array on the hardware (number) stack.
      (sb-alien:with-alien ((scratch (array sb-alien:long 8)))
        (let ((address (sb-sys:sap-int (sb-alien:alien-sap scratch))))
          (assert (< native address top))
          (assert (zerop (mod address 16)))))))

  (with-test (:name :stack-segment-values :skipped-on :interpreter)
    (let ((parent (segment-bounds)))
      (dolist (mode '(:shallow :deep))
        (dolist (expected '(nil (42) (:a :b :c :d :e :f :g :h :i)))
          (let ((actual
                  (multiple-value-list
                   (sb-thread::call-with-stack-segment
                    mode (lambda ()
                           (check-child-stack parent mode)
                           (gc :gen 0)
                           (values-list expected))))))
            (assert (equal parent (segment-bounds)))
            (gc :gen 0)
            (assert (equal actual expected)))))))

  (defvar *segment-binding*)
  (declaim (notinline fresh-segment-cons collect-on-segment))
  (defun fresh-segment-cons (name)
    (cons name :root))

  ;; The child sees only weak pointers and the pre-GC addresses. Neither
  ;; the compiler nor the test harness can keep the referents in its closure.
  (defun collect-on-segment (mode control-weak binding-weak)
    (let ((control-address (sb-kernel:get-lisp-obj-address (weak-pointer-value control-weak)))
          (binding-address (sb-kernel:get-lisp-obj-address (weak-pointer-value binding-weak))))
      (sb-thread::call-with-stack-segment
       mode
       (lambda ()
         (assert (eq *segment-binding* :shadowed))
         (gc :gen 0)
         (let ((control (weak-pointer-value control-weak))
               (binding (weak-pointer-value binding-weak)))
           (assert (and control binding))
           (assert (/= control-address (sb-kernel:get-lisp-obj-address control)))
           (assert (/= binding-address (sb-kernel:get-lisp-obj-address binding))))
         :collected))))

  (declaim (notinline exercise-suspended-parent))
  (defun exercise-suspended-parent (mode x)
    (declare (double-float x) (optimize (speed 3) (debug 0)))
    (let* ((control (fresh-segment-cons :control))
           (*segment-binding* (fresh-segment-cons :binding))
           (control-weak (make-weak-pointer control))
           (binding-weak (make-weak-pointer *segment-binding*))
           ;; Only the outer cons is stack-allocated. Its CAR must be
           ;; rewritten even though the cons itself stays at ADDRESS.
           (local (cons (fresh-segment-cons :inside-dx) x))
           (address (sb-kernel:get-lisp-obj-address local))
           (inside-weak (make-weak-pointer (car local)))
           (inside-address (sb-kernel:get-lisp-obj-address (car local)))
           (spill (* x 1.5d0)))
      (declare (dynamic-extent local))
      (assert (stack-allocated-p local))
      (let ((*segment-binding* :shadowed))
        (assert (eq (collect-on-segment mode control-weak binding-weak) :collected)))
      ;; Compare before following a potentially stale descriptor.
      (assert (eq control (weak-pointer-value control-weak)))
      (assert (eq *segment-binding* (weak-pointer-value binding-weak)))
      (assert (equal control '(:control . :root)))
      (assert (equal *segment-binding* '(:binding . :root)))
      (assert (= address (sb-kernel:get-lisp-obj-address local)))
      (assert (eq (car local) (weak-pointer-value inside-weak)))
      (assert (/= inside-address (sb-kernel:get-lisp-obj-address (car local))))
      (assert (and (stack-allocated-p local) (eql (cdr local) x)))
      (values (+ spill 2.0d0) control-weak binding-weak)))

  (with-test (:name :stack-segment-moving-gc :skipped-on :interpreter)
    (dolist (mode '(:shallow :deep))
      (multiple-value-bind (result control binding)
          (exercise-suspended-parent mode 27.5d0)
        (assert (= result 43.25d0))
        (sb-sys:scrub-control-stack)
        (gc :full t)
        (assert (not (weak-pointer-value control)))
        (assert (not (weak-pointer-value binding))))))

  (with-test (:name :stack-segment-nested :skipped-on :interpreter)
    (let ((parent (segment-bounds)))
      (sb-thread::call-with-stack-segment
       :deep
       (lambda ()
         (let ((child (segment-bounds)))
           (check-child-stack parent :deep)
           (sb-thread::call-with-stack-segment
            :shallow (lambda ()
                       (check-child-stack child :shallow)
                       (gc :full t)))
           (assert (equal child (segment-bounds)))
           (assert (eq :deep sb-thread::*stack-segment-mode*)))))
      (assert (equal parent (segment-bounds))))))

#+sb-effects
(progn
  ;; Eight integer arguments fit in registers on Darwin ARM64. Exercise
  ;; the stack arguments too, then reenter Lisp and collect in the callback.
  (sb-alien:define-alien-callable segment-callback sb-alien:long
      ((a sb-alien:long) (b sb-alien:long) (c sb-alien:long) (d sb-alien:long)
       (e sb-alien:long) (f sb-alien:long) (g sb-alien:long) (h sb-alien:long)
       (i sb-alien:long) (j sb-alien:long))
    (gc :gen 0)
    (+ a b c d e f g h (* 10 i) (* 100 j)))

  (with-test (:name :stack-segment-callback :skipped-on :interpreter)
    (assert (= 1126
               (sb-thread::call-with-stack-segment
                :deep
                (lambda ()
                  (sb-alien:alien-funcall
                   (sb-alien:alien-callable-function 'segment-callback)
                   1 2 3 4 5 6 7 8 9 10))))))

  (defvar *segment-caller*)
  (declaim (notinline segment-parent-only))
  (defun segment-parent-only ()
    (setf *segment-caller* nil)
    (1+ (sb-thread::call-with-stack-segment
         :shallow
         (lambda ()
           (gc :gen 0)
           (gc :gen (1+ sb-vm:+pseudo-static-generation+))
           (let ((frames (sb-debug:list-backtrace :count 64)))
             ;; The call chain continues on the stack that started
             ;; this one.
             (assert (< 0 (length frames) 64))
             (assert (assoc 'segment-parent-only frames)))
           40))))

  (with-test (:name :stack-segment-return-pc :skipped-on :interpreter)
    (let* ((*segment-caller* (compile nil '(lambda () (1+ (segment-parent-only)))))
           (weak (make-weak-pointer *segment-caller*))
           (address (sb-kernel:get-lisp-obj-address *segment-caller*)))
      (assert (= 42 (funcall *segment-caller*)))
      (assert (= address (sb-kernel:get-lisp-obj-address (weak-pointer-value weak))))))

  (with-test (:name :stack-segment-exits)
    (let ((parent (segment-bounds))
          (cleanups 0))
      (assert (eq :local
                  (sb-thread::call-with-stack-segment
                   :deep (lambda () (catch 'local (throw 'local :local))))))
      ;; An exit to the parent unwinds the segment and then completes.
      (assert (eq :escaped
                  (block outside
                    (handler-case
                        (sb-thread::call-with-stack-segment
                         :deep
                         (lambda ()
                           (unwind-protect (return-from outside :escaped)
                             (incf cleanups))))
                      (control-error () :rejected)))))
      (assert (= cleanups 1))
      (assert (eq :escaped
                  (catch 'outside
                    (handler-case
                        (sb-thread::call-with-stack-segment
                         :shallow (lambda () (throw 'outside :escaped)))
                      (control-error () :rejected)))))
      (assert (eq :rejected
                  (handler-case
                      (sb-thread::call-with-stack-segment
                       :shallow (lambda () (throw 'nowhere :escaped)))
                    (control-error () :rejected))))
      (assert (equal parent (segment-bounds)))
      (assert (eq :restored (catch 'outside (throw 'outside :restored)))))))

#+sb-effects
(with-test (:name :stack-segment-remote-gc)
  ;; Park an allocated child as well as the original thread stack. The
  ;; collector must discover both while this thread waits on the grandchild.
  (sb-thread::call-with-stack-segment
   :shallow
   (lambda ()
     (let* ((root (fresh-segment-cons :parent))
            (weak (make-weak-pointer root))
            (address (sb-kernel:get-lisp-obj-address root)))
       (sb-thread::call-with-stack-segment
        :deep
        (lambda ()
          (sb-thread:join-thread (sb-thread:make-thread (lambda () (gc :gen 0))))
          (assert (weak-pointer-value weak))
          (assert (/= address (sb-kernel:get-lisp-obj-address (weak-pointer-value weak))))))
       (assert (eq root (weak-pointer-value weak)))
       (assert (equal root '(:parent . :root)))))))

#+sb-effects
(require :sb-posix)
#+sb-effects
(with-test (:name :stack-segment-guards)
  ;; Warm the cache so these probes also cover a reused mapping.
  (sb-thread::call-with-stack-segment :shallow (constantly nil))
  ;; Ask the kernel to read a byte. This checks the actual protections
  ;; without taking a fatal fault or lowering a guard from Lisp.
  (multiple-value-bind (reader writer) (sb-unix:unix-pipe)
    (unwind-protect
         (sb-thread::call-with-stack-segment
          :deep
          (lambda ()
            (let* ((bounds (segment-bounds))
                   (limit (second bounds))
                   (native (fourth bounds))
                   (page (sb-alien:extern-alien "os_reported_page_size" sb-alien:int))
                   (soft (sb-alien:extern-alien "os_vm_page_size" sb-alien:unsigned-long)))
              ;; Scrub this stack while it is the inactive parent, then
              ;; check that both of its control stack guards still work.
              (sb-thread::call-with-stack-segment :shallow (lambda () (gc :gen 0)))
              (flet ((probe (address readable)
                       (multiple-value-bind (count errno)
                           (sb-unix:unix-write writer (sb-sys:int-sap address) 0 1)
                         (if readable
                             (assert (eql count 1))
                             (assert (and (null count) (= errno sb-posix:efault)))))))
                ;; Upward control and binding stacks. The downward native
                ;; stack's hard guard abuts the binding stack's hard guard.
                (probe (1- (- limit page soft)) t)
                (probe (- limit page soft) nil)
                (probe (- limit page) nil)
                (probe (1- limit) nil)
                (probe limit t)
                (probe (1- (- native (* 2 page))) t)
                (probe (- native (* 2 page)) nil)
                (probe (- native page) nil)
                (probe (1- native) nil)
                (probe native nil)
                (probe (+ native page) nil)
                (probe (1- (+ native (* 2 page))) nil)
                (probe (+ native (* 2 page)) t)))))
      (sb-unix:unix-close writer)
      (sb-unix:unix-close reader))))

#+sb-effects
(progn
  (defun exhaust-child-stack ()
    (exhaust-child-stack)
    (exhaust-child-stack))

  (with-test (:name :stack-segment-overflow :skipped-on :interpreter)
    (symbol-macrolet ((fatal (sb-alien:extern-alien "lose_on_corruption_p" sb-alien:int)))
      (let ((old fatal)
            (parent (segment-bounds)))
        (unwind-protect
             (progn
               ;; As in exhaust.impure.lisp, let the soft guard signal.
               (setf fatal 0)
               (assert (eq :caught
                           (handler-case
                               (sb-thread::call-with-stack-segment :deep #'exhaust-child-stack)
                             (storage-condition () :caught))))
               ;; A locally handled overflow can leave the child's
               ;; guard down while the parent copies several values.
               (assert (equal '(:caught 42)
                              (multiple-value-list
                               (sb-effects::handle
                                   (handler-case (exhaust-child-stack)
                                     (storage-condition () (values :caught 42))))))))
          (setf fatal old))
        (assert (equal parent (segment-bounds)))
        (gc :gen 0)
        (assert (eq :back
                    (sb-thread::call-with-stack-segment :shallow (lambda () :back))))))))

#+sb-effects
(progn
  (sb-effects::deffect suspend-once ())

  (defun check-tail-space (mode forward)
    (declare (optimize (speed 3) (debug 1)))
    (let ((parent (segment-bounds))
          (control nil) (bindings nil) (calls 0))
      (labels ((clause (k)
                 ;; Measure from the same place on every visit. Keeping one
                 ;; native child alone would miss recursive Lisp drivers.
                 (let ((sp (sb-sys:sap-int (sb-kernel:current-sp)))
                       (bsp (sb-sys:sap-int (sb-kernel:binding-stack-pointer-sap))))
                   (unless control (setf control sp bindings bsp))
                   (assert (= control sp))
                   (assert (= bindings bsp))
                   (assert (= 1 (length sb-effects::*resumptions*))))
                 (when (= (incf calls) 10000) (gc :gen 0))
                 (if (eq mode :deep)
                     (sb-effects::resume k 1)
                     (sb-effects::resume-with k 1
                       (suspend-once (next) (clause next)))))
               (stream-requests ()
                 (loop repeat 20000 sum (sb-effects::perform 'suspend-once)))
               (body ()
                 (if forward
                     (sb-effects::handle-shallow (sb-effects::handle (stream-requests)))
                     (stream-requests))))
        (assert (= 20000
                   (if (eq mode :deep)
                       (sb-effects::handle (body) (suspend-once (k) (clause k)))
                       (sb-effects::handle-shallow (body) (suspend-once (k) (clause k)))))))
      (assert (= calls 20000))
      (assert (null sb-effects::*resumptions*))
      (assert (equal parent (segment-bounds)))))

  (with-test (:name :constant-space-tail-resumption :skipped-on :interpreter)
    (dolist (mode '(:shallow :deep))
      (check-tail-space mode nil)
      (check-tail-space mode t)))

  (with-test (:name :one-shot-owner-and-mode)
    (flet ((shallow (k value) (sb-effects::resume-with k value))
           (check (k resume wrong-resume)
             (assert (eq :wrong-thread
                         (sb-thread:join-thread
                          (sb-thread:make-thread
                           (lambda ()
                             (handler-case (funcall resume k :stolen)
                               (sb-effects::wrong-resumption-thread () :wrong-thread)))))))
             (assert (eq :wrong-mode
                         (handler-case (funcall wrong-resume k :wrong)
                           (sb-effects::wrong-resumption-mode () :wrong-mode))))
             (funcall resume k :owner)))
      (assert (eq :owner
                  (sb-effects::handle-shallow (sb-effects::perform 'suspend-once)
                    (suspend-once (k) (check k #'shallow #'sb-effects::resume)))))
      (assert (eq :owner
                  (sb-effects::handle (sb-effects::perform 'suspend-once)
                    (suspend-once (k) (check k #'sb-effects::resume #'shallow)))))))

  (with-test (:name :deep-one-shot-between-operations)
    ;; A second suspension on the same segment must not revive the first K.
    (let (first)
      (flet ((check-spent ()
               (assert (eq :spent
                           (handler-case (sb-effects::resume first :again)
                             (sb-effects::consumed-resumption () :spent))))))
        (assert (equal '(:first :second)
                       (sb-effects::handle
                           (list (sb-effects::perform 'suspend-once)
                                 (progn (check-spent) (sb-effects::perform 'suspend-once)))
                         (suspend-once (k)
                           (if first
                               (progn (check-spent) (sb-effects::resume k :second))
                               (progn (setf first k) (sb-effects::resume k :first)))))))
        (check-spent))))

  (declaim (notinline retain-stream-handles))
  (defun retain-stream-handles (mode)
    (declare (optimize (speed 3) (debug 1)))
    (let ((handles (make-array 128)) (i 0) (marker (fresh-segment-cons :driver)))
      (labels ((clause (k)
                 ;; The lookup record can live in the driver frame. K
                 ;; escapes for the rest of the stream and beyond.
                 (assert (not (stack-allocated-p k)))
                 (assert (eq :driver (car marker)))
                 (unless (zerop i)
                     (let ((old (aref handles (1- i))))
                       (assert (not (eq old k)))
                       (assert (handler-case (progn (sb-effects::cancel old) nil)
                                 (sb-effects::consumed-resumption () t)))))
                 (setf (aref handles i) k)
                 (when (zerop (mod (incf i) 32)) (gc :gen 0))
                 (if (eq mode :deep)
                     (sb-effects::resume k 1)
                     (sb-effects::resume-with k 1
                       (suspend-once (next) (clause next)))))
               (body ()
                 (loop repeat (length handles) sum (sb-effects::perform 'suspend-once))))
        (assert (= (length handles)
                   (if (eq mode :deep)
                       (sb-effects::handle (body) (suspend-once (k) (clause k)))
                       (sb-effects::handle-shallow (body) (suspend-once (k) (clause k)))))))
      (values handles (make-weak-pointer marker))))

  (with-test (:name :retained-stream-handles)
    (dolist (mode '(:deep :shallow))
      (multiple-value-bind (handles marker) (retain-stream-handles mode)
        ;; The escaped handles must retain no closed-over driver state.
        (sb-sys:scrub-control-stack)
        (gc :full t)
        (assert (not (weak-pointer-value marker)))
        (assert (= (length handles) (length (remove-duplicates handles :test #'eq))))
        ;; Reuse the native mapping while the old handles remain live.
        (assert (eq :fresh
                    (sb-effects::handle (sb-effects::perform 'suspend-once)
                      (suspend-once (fresh)
                        (loop for k across handles do
                          (assert (handler-case
                                      (progn
                                        (if (eq mode :deep)
                                            (sb-effects::resume k nil)
                                            (sb-effects::resume-with k nil))
                                        nil)
                                    (sb-effects::consumed-resumption () t))))
                        (sb-effects::resume fresh :fresh))))))))

  (with-test (:name :one-shot-discontinue-and-cancel)
    (let ((problem (make-condition 'simple-error))
          (parent (segment-bounds))
          (cleanups 0))
      (flet ((spent (thunk)
               (assert (eq :spent
                           (handler-case (funcall thunk)
                             (sb-effects::consumed-resumption () :spent))))))
        (assert
         (eq :cancelled
             (sb-effects::handle
                 (unwind-protect (sb-effects::perform 'suspend-once) (incf cleanups))
               (suspend-once (k)
                 (assert (eq :wrong-mode
                             (handler-case (sb-effects::discontinue-with k problem)
                               (sb-effects::wrong-resumption-mode () :wrong-mode))))
                 (assert (eq :wrong-thread
                             (sb-thread:join-thread
                              (sb-thread:make-thread
                               (lambda ()
                                 (handler-case (sb-effects::cancel k)
                                   (sb-effects::wrong-resumption-thread () :wrong-thread)))))))
                 (assert (eq :blocked
                             (handler-case (sb-sys:without-gcing (sb-effects::cancel k))
                               (sb-effects::effect-barrier () :blocked))))
                 (assert (zerop cleanups))
                 (prog1 (sb-effects::cancel k)
                   (spent (lambda () (sb-effects::resume k nil)))
                   (spent (lambda () (sb-effects::discontinue k problem)))
                   (spent (lambda () (sb-effects::cancel k))))))))
        (assert (= cleanups 1))
        (assert (equal parent (segment-bounds)))
        (assert
         (eq problem
             (sb-effects::handle-shallow
                 (unwind-protect
                      (handler-case (sb-effects::perform 'suspend-once)
                        (simple-error (condition) condition))
                   (incf cleanups))
               (suspend-once (k)
                 (assert (eq :wrong-mode
                             (handler-case (sb-effects::discontinue k problem)
                               (sb-effects::wrong-resumption-mode () :wrong-mode))))
                 ;; An invalid condition must never be interpreted as
                 ;; the private cancellation request, even at safety 0.
                 (assert (eq :invalid
                             (handler-case
                                 (locally (declare (optimize (safety 0)))
                                   (sb-effects::discontinue-with k :cancel))
                               (type-error () :invalid))))
                 (prog1 (sb-effects::discontinue-with k problem)
                   (spent (lambda () (sb-effects::resume-with k nil)))
                   (spent (lambda () (sb-effects::discontinue-with k problem)))
                   (spent (lambda () (sb-effects::cancel k))))))))
        (assert (= cleanups 2))
        (assert (equal parent (segment-bounds))))))

  (with-test (:name :one-shot-reentrant-and-repeated)
    (let ((saved nil))
      (flet ((try-again ()
               (handler-case (sb-effects::resume-with saved :again)
                 (sb-effects::consumed-resumption () :consumed))))
        (assert
         (eq :returned
             (sb-effects::handle-shallow
                 (progn (sb-effects::perform 'suspend-once)
                        (assert (eq :consumed (try-again)))
                        :returned)
               (suspend-once (k)
                 (setf saved k)
                 (prog1 (sb-effects::resume-with k :first)
                   (assert (eq :consumed (try-again))))))))
        (assert (eq :consumed (try-again))))))

  (with-test (:name :one-shot-parked-root)
    (let (weak address)
      (assert
       (equal '(:suspended . :root)
              (sb-effects::handle-shallow
                  (let ((root (fresh-segment-cons :suspended)))
                    (setf weak (make-weak-pointer root)
                          address (sb-kernel:get-lisp-obj-address root))
                    (sb-effects::perform 'suspend-once)
                    (assert (eq root (weak-pointer-value weak)))
                    root)
                (suspend-once (k)
                  (sb-thread:join-thread (sb-thread:make-thread (lambda () (gc :gen 0))))
                  (assert (weak-pointer-value weak))
                  (assert (/= address (sb-kernel:get-lisp-obj-address (weak-pointer-value weak))))
                  (sb-effects::resume-with k nil))))))))

#+sb-effects
(progn
  (sb-effects::deffect deliver (value))
  (sb-effects::deffect inspect-handler ())
  (sb-effects::deffect deliver-eight (a b c d e f g h))

  (defun check-empty-request (boundary)
    (assert (null (sb-effects::boundary-argument-context boundary)))
    (assert (null (sb-effects::boundary-operation boundary))))

  (with-test (:name :moving-gc-before-argument-copy)
    ;; Collect after the operation has suspended, before the driver reads
    ;; any arguments. Keeping the original objects here would mask lost
    ;; roots. Check both the register prefix and the stack suffix.
    (dolist (mode '(:shallow :deep))
      (let ((weak (make-array 8)) (addresses (make-array 8)) (calls 0))
        (labels ((argument (i)
                   (let ((x (fresh-segment-cons i)))
                     (setf (aref weak i) (make-weak-pointer x)
                           (aref addresses i) (sb-kernel:get-lisp-obj-address x))
                     x))
                 (send-arguments ()
                   (gc :gen 0)
                   (sb-effects::perform 'deliver-eight
                                        (argument 0) (argument 1) (argument 2) (argument 3)
                                        (argument 4) (argument 5) (argument 6) (argument 7)))
                 (collect (original boundary clause operation context count stackp)
                   (incf calls)
                   (assert (= count 8))
                   (check-empty-request boundary)
                   (if (eq mode :shallow)
                       (gc :gen 0)
                       (sb-thread:join-thread
                        (sb-thread:make-thread (lambda () (gc :gen 0)))))
                   (dotimes (i 8)
                     (let ((x (weak-pointer-value (aref weak i))))
                       (assert x)
                       (assert (/= (aref addresses i) (sb-kernel:get-lisp-obj-address x)))))
                   (funcall original boundary clause operation context count stackp))
                 (check (k a b c d e f g h)
                   ;; Retire the child before using the clause parameters.
                   (if (eq mode :shallow)
                       (sb-effects::resume-with k nil)
                       (sb-effects::resume k nil))
                   (gc :full t)
                   (loop for x in (list a b c d e f g h) for i from 0 do
                     (assert (eq x (weak-pointer-value (aref weak i))))
                     (assert (equal x (cons i :root))))
                   :checked))
          (sb-int:encapsulate 'sb-effects::dispatch-clause 'argument-gc #'collect)
          (unwind-protect
               (assert (eq :checked
                           (if (eq mode :shallow)
                               (sb-effects::handle-shallow (send-arguments)
                                 (deliver-eight (k a b c d e f g h)
                                   (check k a b c d e f g h)))
                               (sb-effects::handle
                                   (sb-effects::handle-shallow
                                       (sb-effects::handle (send-arguments)))
                                 (deliver-eight (k a b c d e f g h)
                                   (check k a b c d e f g h))))))
            (sb-int:unencapsulate 'sb-effects::dispatch-clause 'argument-gc))
          (assert (= calls 1))))))

  (with-test (:name :moving-gc-before-reply-copy)
    ;; Collect on the receiving stack, after attachment but before PERFORM
    ;; (or an intervening driver) reads the resumer's &MORE area.
    (dolist (mode '(:shallow :forwarded :parked))
      (let ((weak (make-array 8)) (addresses (make-array 8)) (calls 0))
        (labels ((reply (i)
                   (let ((x (fresh-segment-cons i)))
                     (setf (aref weak i) (make-weak-pointer x)
                           (aref addresses i) (sb-kernel:get-lisp-obj-address x))
                     x))
                 (send-reply (k)
                   (gc :gen 0)
                   (if (eq mode :shallow)
                       (sb-effects::resume-with k
                           (values (reply 0) (reply 1) (reply 2) (reply 3)
                                   (reply 4) (reply 5) (reply 6) (reply 7)))
                       (sb-effects::resume k (reply 0) (reply 1) (reply 2) (reply 3)
                                             (reply 4) (reply 5) (reply 6) (reply 7))))
                 (collect (original definition context)
                   (multiple-value-bind (kind input) (funcall original definition context)
                     (when (eql kind 8)
                       (assert (null (sb-effects::boundary-input sb-effects::*boundary*)))
                       (when (= (incf calls) 1)
                         (if (eq mode :shallow)
                             (gc :gen 0)
                             (sb-thread:join-thread
                              (sb-thread:make-thread (lambda () (gc :gen 0)))))
                         (dotimes (i 8)
                           (let ((x (weak-pointer-value (aref weak i))))
                             (assert x)
                             (assert (/= (aref addresses i)
                                         (sb-kernel:get-lisp-obj-address x)))))))
                     (values kind input)))
                 (run ()
                   (ecase mode
                     (:shallow
                      (sb-effects::handle-shallow (sb-effects::perform 'suspend-once)
                        (suspend-once (k) (send-reply k))))
                     (:forwarded
                      (sb-effects::handle
                          (sb-effects::handle-shallow
                              (sb-effects::handle (sb-effects::perform 'suspend-once)))
                        (suspend-once (k) (send-reply k))))
                     (:parked
                      (send-reply
                       (sb-effects::handle (sb-effects::perform 'suspend-once)
                         (suspend-once (k) k)))))))
          (sb-int:encapsulate 'sb-effects::request-effect 'reply-gc #'collect)
          (unwind-protect
               (let ((results (multiple-value-list (run))))
                 (assert (= calls (if (eq mode :forwarded) 3 1)))
                 (assert (= (length results) 8))
                 (gc :full t)
                 (loop for x in results for i from 0 do
                   (assert (eq x (weak-pointer-value (aref weak i))))
                   (assert (equal x (cons i :root)))))
            (sb-int:unencapsulate 'sb-effects::request-effect 'reply-gc))))))

  (with-test (:name :multiple-value-attachment-refusal)
    ;; A rejected transfer must not leave a pointer into the abandoned
    ;; %RESUME frame, or consume the handle or install its replacement.
    (assert (equal '(1 2 3)
                   (sb-effects::handle-shallow
                       (multiple-value-list (sb-effects::perform 'suspend-once))
                     (suspend-once (k)
                       (let ((boundary (cdar sb-effects::*resumptions*)))
                         (assert (handler-case
                                     (sb-sys:without-gcing
                                       (sb-effects::resume-with k (values :a :b)
                                         (suspend-once (next) (sb-effects::cancel next)))
                                       nil)
                                   (sb-effects::effect-barrier () t)))
                         (assert (null (sb-effects::boundary-input boundary)))
                         (assert (null (sb-effects::boundary-input-kind boundary)))
                         (gc :full t)
                         (sb-effects::resume-with k (values 1 2 3))))))))

  (with-test (:name :rejected-clause-table)
    ;; Refuse a native attachment after installing a replacement. The
    ;; failed attempt must leave neither its entries nor a spent handle.
    (assert
     (= 42 (sb-effects::handle-shallow
               (+ (sb-effects::perform 'suspend-once)
                  (sb-effects::perform 'deliver 40))
             (suspend-once (k)
               (let ((boundary (cdar sb-effects::*resumptions*)))
                 (assert (handler-case
                             (sb-sys:without-gcing
                               (sb-effects::resume-with k -1
                                 (suspend-once (s) (sb-effects::cancel s))
                                 (deliver (s x) (sb-effects::resume-with s (- x))))
                               nil)
                           (sb-effects::effect-barrier () t)))
                 (assert (null (sb-effects::boundary-clauses boundary)))
                 (assert (simple-vector-p sb-effects::*cached-clause-table*))
                 (assert (every #'null sb-effects::*cached-clause-table*))
                 (gc :full t)
                 (sb-effects::resume-with k 2
                   (deliver (s x) (sb-effects::resume-with s x))
                   (suspend-once (s) (sb-effects::cancel s)))))))))

  (with-test (:name :argument-context-lifetime)
    (assert (eq :ok
                (sb-effects::handle
                    (progn
                      (assert (handler-case
                                  (sb-sys:without-gcing
                                    (sb-effects::perform 'deliver :blocked)
                                    nil)
                                (sb-effects::effect-barrier () t)))
                      (check-empty-request sb-effects::*boundary*)
                      (sb-effects::perform 'deliver :ok))
                  (deliver (k x) (sb-effects::resume k x)))))
    (dolist (action '(:resume :cancel))
      (let* ((k (sb-effects::handle-shallow
                    (sb-effects::perform 'deliver-eight 1 2 3 4 5 6 7 8)
                  (deliver-eight (k a b c d e f g h)
                    (assert (= 36 (+ a b c d e f g h)))
                    k)))
             (boundary (sb-effects::parked-boundary k)))
        (check-empty-request boundary)
        (gc :full t)
        (ecase action
          (:resume (assert (eq :ok (sb-effects::resume-with k :ok))))
          (:cancel (assert (eq :cancelled (sb-effects::cancel k)))))
        (assert (null (sb-effects::parked-boundary k))))))

  ;; Watch the unselected clause itself, without retaining its table or
  ;; confusing the lifetime of its closed-over value with its own.
  (declaim (notinline watch-deliver-clause))
  (defun watch-deliver-clause ()
    (let ((function (sb-effects::find-clause 'deliver sb-effects::*boundary*)))
      (assert (sb-kernel:closurep function))
      (make-weak-pointer function)))

  (with-test (:name :parked-handler-lifetime :skipped-on :interpreter)
    (let ((marker (fresh-segment-cons :retained)) weak)
      (assert
       (equal '(42 :retained . :root)
              (sb-effects::handle
                  (sb-effects::handle
                      (progn (setf weak (watch-deliver-clause))
                             (sb-effects::perform 'suspend-once)
                             (sb-effects::perform 'deliver 42))
                    (suspend-once (k)
                      (sb-effects::perform 'inspect-handler)
                      (sb-effects::resume k nil))
                    (deliver (k value) (sb-effects::resume k (cons value marker))))
                (inspect-handler (k)
                  (gc :full t)
                  (assert (weak-pointer-value weak))
                  (sb-effects::resume k nil))))))
    (let ((marker (fresh-segment-cons :released)) weak)
      (assert
       (eq :back
           (sb-effects::handle-shallow
               (progn (setf weak (watch-deliver-clause))
                      (sb-effects::perform 'suspend-once))
             (suspend-once (k)
               ;; A live shallow K must not keep the old table alive.
               (gc :full t)
               (assert (not (weak-pointer-value weak)))
               (sb-effects::resume-with k :back))
             (deliver (k value) (sb-effects::resume-with k (cons value marker))))))))

  (with-test (:name :moving-gc-clause-table :skipped-on :interpreter)
    ;; Promote the spare before storing a young closure. The GC must
    ;; update the function in the old vector before dispatch.
    (setf sb-effects::*cached-clause-table* nil)
    (sb-effects::handle :warm
      (suspend-once (k) k)
      (deliver (k x) (sb-effects::resume k x)))
    (let* ((spare sb-effects::*cached-clause-table*)
           (address (sb-kernel:get-lisp-obj-address spare)))
      (assert (and (simple-vector-p spare) (every #'null spare)))
      (sb-thread:join-thread (sb-thread:make-thread (lambda () (gc :gen 0))))
      (assert (/= address (sb-kernel:get-lisp-obj-address spare)))
      (let ((marker (fresh-segment-cons :captured)))
        (assert
         (equal '(42 :captured . :root)
                (sb-effects::handle
                    (let* ((weak (watch-deliver-clause))
                           (old (sb-kernel:get-lisp-obj-address (weak-pointer-value weak))))
                      (assert (eq spare (sb-effects::boundary-clauses sb-effects::*boundary*)))
                      (gc :gen 0)
                      (let ((new (sb-effects::find-clause 'deliver sb-effects::*boundary*)))
                        (assert (eq new (weak-pointer-value weak)))
                        (assert (/= old (sb-kernel:get-lisp-obj-address new))))
                      (sb-effects::perform 'deliver 42))
                  (suspend-once (k) k)
                  (deliver (k x) (sb-effects::resume k (cons x marker)))))))
      (assert (eq spare sb-effects::*cached-clause-table*))
      (assert (every #'null spare))))

  (with-test (:name :deep-parked-argument)
    ;; The outer driver receives no copy of the argument. It stays live
    ;; across the second operation on the parked inner clause's stack.
    (let (weak address)
      (assert
       (equal '(:payload . :root)
              (sb-effects::handle
                  (sb-effects::handle
                      (sb-effects::perform 'deliver (fresh-segment-cons :payload))
                    (deliver (k value)
                      (setf weak (make-weak-pointer value)
                            address (sb-kernel:get-lisp-obj-address value))
                      (sb-effects::perform 'suspend-once)
                      (assert (eq value (weak-pointer-value weak)))
                      (sb-effects::resume k value)))
                (suspend-once (k)
                  (sb-thread:join-thread (sb-thread:make-thread (lambda () (gc :gen 0))))
                  (assert (weak-pointer-value weak))
                  (assert (/= address (sb-kernel:get-lisp-obj-address (weak-pointer-value weak))))
                  (gc :full t)
                  (sb-effects::resume k nil)))))))

  (declaim (notinline suspend-dynamic-caller))
  (defun suspend-dynamic-caller ()
    (setf *segment-caller* nil)
    (sb-effects::perform 'suspend-once))

  (with-test (:name :deep-parked-return-pc)
    ;; No function reference is passed to the driver. The return PC in
    ;; the suspended computation must keep this anonymous code pinned.
    (let* ((*segment-caller* (compile nil '(lambda () (+ (suspend-dynamic-caller)
                                                         (suspend-dynamic-caller)))))
           (weak (make-weak-pointer *segment-caller*))
           (address (sb-kernel:get-lisp-obj-address *segment-caller*))
           (count 0))
      (assert (= 42
                 (sb-effects::handle (funcall *segment-caller*)
                   (suspend-once (k)
                     (if (= (incf count) 1)
                         (gc :gen 0)
                         (sb-thread:join-thread
                          (sb-thread:make-thread (lambda () (gc :full t)))))
                     (assert (weak-pointer-value weak))
                     (assert (= address
                                (sb-kernel:get-lisp-obj-address (weak-pointer-value weak))))
                     (sb-effects::resume k 21)))))
      (assert (= count 2)))))

#+sb-effects
(progn
  (declaim (notinline park-segment))
  (defun park-segment ()
    (sb-effects::handle (sb-effects::perform 'suspend-once)
      (suspend-once (k) k)))

  (defun parked-token (k)
    (sb-effects::boundary-token (sb-effects::parked-boundary k)))

  (defun cached-stack-address ()
    (sb-sys:sap-int (sb-vm::current-thread-offset-sap sb-vm::thread-cached-stack-slot)))

  ;; Call immediately after parking. Only retain numeric addresses across
  ;; retirement, since the entire mapping can be cleared or unmapped.
  (defun newest-boundary-address (k)
    (let* ((segment (sb-vm::current-thread-offset-sap sb-vm::thread-inactive-stacks-slot))
           (b (sb-effects::parked-boundary k))
           (address (sb-kernel:get-lisp-obj-address b)))
      (assert (sb-effects::boundary-may-park b))
      (assert (null (sb-effects::boundary-parent b)))
      (check-empty-request b)
      (assert (< (segment-address segment 'sb-vm::control-start)
                 address (segment-address segment 'sb-vm::control-end)))
      address))

  (declaim (notinline install-boundary-root))
  (defun install-boundary-root (k)
    ;; Lend an otherwise empty slot a young object with no other owner.
    (let ((b (sb-effects::parked-boundary k)) (x (fresh-segment-cons :parked)))
      (assert (null (sb-effects::boundary-input b)))
      (setf (sb-effects::boundary-input b) x)
      (values (make-weak-pointer x) (sb-kernel:get-lisp-obj-address x))))

  (with-test (:name :moving-gc-parked-registry)
    ;; The boundary is stationary. Its boxed contents must move, even
    ;; after the installing frame is gone and another thread collects.
    (gc :full t)
    (let* ((k (park-segment)) (address (newest-boundary-address k)))
      (assert (typep k 'sb-effects:resumption))
      (multiple-value-bind (weak old) (install-boundary-root k)
        (sb-sys:scrub-control-stack)
        (sb-thread:join-thread (sb-thread:make-thread (lambda () (gc :gen 0))))
        (assert (= address (newest-boundary-address k)))
        (let ((x (shiftf (sb-effects::boundary-input (sb-effects::parked-boundary k)) nil)))
          (assert (and x (eq x (weak-pointer-value weak))))
          (assert (/= old (sb-kernel:get-lisp-obj-address x)))))
      (assert (eq :back (sb-effects::resume k :back)))
      (let* ((cached (cached-stack-address)) (fresh (park-segment)))
        (when (plusp cached) (assert (= address (newest-boundary-address fresh))))
        (assert (not (eq k fresh)))
        (assert (null (sb-effects::parked-boundary k)))
        (gc :full t)
        (assert (handler-case (progn (sb-effects::cancel k) nil)
                  (sb-effects::consumed-resumption () t)))
        (assert (eq :cancelled (sb-effects::cancel fresh)))
        (assert (zerop (sb-effects::parked-resumption-count))))))

  (with-test (:name :resumption-validation)
    ;; Only the handle itself names its suspension. Neither the native
    ;; stack ID nor a look-alike object claims it.
    (let* ((k (park-segment))
           (b (sb-effects::parked-boundary k)))
      (dolist (invalid (list nil :claimed (parked-token k) most-negative-fixnum
                             (sb-effects::resumption-boundary-address k)))
        (assert (handler-case (progn (sb-effects::cancel invalid) nil)
                  (type-error () t))))
      (assert (handler-case (progn (sb-effects::resume-with k :wrong) nil)
                (sb-effects::wrong-resumption-mode () t)))
      (assert (eq b (sb-effects::parked-boundary k)))
      (assert (eq :ok (sb-effects::resume k :ok)))
      (assert (handler-case (progn (sb-effects::cancel k) nil)
                (sb-effects::consumed-resumption () t)))))

  (declaim (notinline weak-parked-handle))
  (defun weak-parked-handle ()
    (let ((k (park-segment)))
      (values (make-weak-pointer k) (sb-kernel:get-lisp-obj-address k))))

  (with-test (:name :parked-boundary-roots-handle)
    ;; The original driver is gone. The parked boundary is now the only
    ;; strong reference to a young handle, and it must follow it.
    (multiple-value-bind (weak old) (weak-parked-handle)
      (sb-sys:scrub-control-stack)
      (gc :gen 0)
      (let ((k (weak-pointer-value weak)))
        (assert (and k (/= old (sb-kernel:get-lisp-obj-address k))))
        (assert (equal (list k) (sb-effects:list-resumptions)))
        (assert (eq :back (sb-effects::resume k :back)))
        (assert (handler-case (progn (sb-effects::cancel k) nil)
                  (sb-effects::consumed-resumption () t))))
      (assert (zerop (sb-effects::parked-resumption-count)))))

  (with-test (:name :resumption-owners)
    ;; Another thread must refuse a handle without following it,
    ;; including after its owner has exited.
    (flet ((worker (foreign)
             (sb-thread:join-thread
              (sb-thread:make-thread
               (lambda ()
                 (let ((k (park-segment)))
                   (assert (not (eq k foreign)))
                   (assert (handler-case (progn (sb-effects::cancel foreign) nil)
                             (sb-effects::wrong-resumption-thread () t)))
                   (assert (eq :mine (sb-effects::resume k :mine)))
                   k))))))
      (let ((k (park-segment)))
        (worker (worker k))
        (assert (eq :mine (sb-effects::resume k :mine))))))

  (with-test (:name :delayed-boundary-segments)
    ;; Occupy every slot, including newly mapped stacks. Try stale
    ;; handles again with another full batch parked in the other mode.
    (let* ((n 32)
           (handles (loop repeat n for k = (park-segment)
                          do (newest-boundary-address k) collect k))
           (records (mapcar (lambda (k) (sb-kernel:get-lisp-obj-address
                                         (sb-effects::parked-boundary k))) handles)))
      (assert (= n (length (remove-duplicates records))))
      (gc :full t)
      (loop for k in handles for i from 0 do
        (if (evenp i)
            (assert (= i (sb-effects::resume k i)))
            (assert (eq :cancelled (sb-effects::cancel k)))))
      (gc :full t)
      (let ((fresh
              (loop repeat n for k =
                      (sb-effects::handle-shallow (sb-effects::perform 'suspend-once)
                        (suspend-once (k) k))
                    do (newest-boundary-address k) collect k)))
        (gc :full t)
        (dolist (old handles)
          (assert (handler-case (progn (sb-effects::resume old nil) nil)
                    (sb-effects::consumed-resumption () t))))
        (loop for k in fresh for i from 0 do
          (assert (= i (sb-effects::resume-with k i)))))
      (assert (zerop (sb-effects::parked-resumption-count)))))

  (with-test (:name :delayed-non-tail-ownership)
    ;; The inner RESUME has finished the native stack, but the second
    ;; clause still owns its results. The delayed driver must retire the
    ;; record only after that clause returns.
    (let* ((parent (segment-bounds))
           (k (sb-effects::handle
                  (progn (sb-effects::perform 'suspend-once)
                         (sb-effects::perform 'deliver :live))
                (suspend-once (k) k)
                (deliver (next x)
                  (let* ((b (cdar sb-effects::*resumptions*))
                         (address (sb-kernel:get-lisp-obj-address b)))
                    (multiple-value-prog1 (sb-effects::resume next x :more)
                      (sb-effects::handle
                          (progn
                            (assert (/= address (sb-kernel:get-lisp-obj-address
                                                 sb-effects::*boundary*)))
                            (gc :full t)))
                      (assert (eql 2 (sb-effects::boundary-exit b)))))))))
      (assert (equal '(:live :more) (multiple-value-list (sb-effects::resume k nil))))
      (assert (null (sb-effects::parked-boundary k)))
      (assert (equal parent (segment-bounds)))))

  (declaim (notinline retire-boundary))
  (defun retire-boundary ()
    ;; Neither the returned object nor the unselected clause should survive.
    (gc :gen 0)
    (let ((result (fresh-segment-cons :result))
          (closed (fresh-segment-cons :clause)))
      (assert (eq result
                  (sb-effects::handle result
                    (suspend-once (k) (sb-effects::resume k closed)))))
      (values (make-weak-pointer result) (make-weak-pointer closed))))

  (with-test (:name :moving-gc-nested-boundaries)
    (multiple-value-bind (result closed) (retire-boundary)
      (sb-sys:scrub-control-stack)
      (sb-thread:join-thread (sb-thread:make-thread (lambda () (gc :gen 0))))
      (assert (not (weak-pointer-value result)))
      (assert (not (weak-pointer-value closed))))
    ;; Follow the parent link while its stack is inactive, after a GC
    ;; has scanned both records. Only close over the numeric address.
    (sb-effects::handle-shallow
        (let ((address (sb-kernel:get-lisp-obj-address sb-effects::*boundary*)))
          (assert (stack-allocated-p sb-effects::*boundary*))
          (sb-effects::handle
              (progn
                (assert (stack-allocated-p sb-effects::*boundary*))
                (gc :full t)
                (assert (= address (sb-kernel:get-lisp-obj-address
                                    (sb-effects::boundary-parent sb-effects::*boundary*))))))
          (assert (= address (sb-kernel:get-lisp-obj-address sb-effects::*boundary*))))))

  #+arena-allocator
  (with-test (:name :handler-arena-refusal)
    ;; Check before destroying the arena and clear the slot even on
    ;; failure. An arena allocation must never become a thread root.
    (dolist (warm '(nil t))
      (setf sb-effects::*cached-clause-table* nil)
      (when warm
        (sb-effects::handle :warm
          (suspend-once (k) k)
          (inspect-handler (k) k)))
      (let ((before (segment-bounds))
            (table sb-effects::*cached-clause-table*)
            (arena (sb-vm::new-arena 1048576)))
        (unwind-protect
             (progn
               (sb-vm:with-arena (arena)
                 (assert (handler-case (progn (sb-effects::handle :unexpected) nil)
                           (sb-effects::effect-barrier () t)))
                 (assert (handler-case
                             (progn
                               (sb-effects::handle :unexpected
                                 (suspend-once (k) k)
                                 (inspect-handler (k) k))
                               nil)
                           (sb-effects::effect-barrier () t))))
               (assert (equal before (segment-bounds)))
               (assert (eq table sb-effects::*cached-clause-table*)))
          (setf sb-effects::*cached-clause-table* nil)
          (sb-vm::destroy-arena arena)))
      (gc :gen 0)
      (assert (eq :ok (sb-effects::handle-shallow :ok)))))

  (defvar *handoff-cleanups* 0)

  (declaim (notinline park-clause-table))
  (defun park-clause-table (mode)
    (ecase mode
      (:deep
       (sb-effects::handle
           (unwind-protect
                (list (sb-effects::perform 'suspend-once)
                      (sb-effects::perform 'deliver 41))
             (incf *handoff-cleanups*))
         (suspend-once (k) k)
         (deliver (k x) (sb-effects::resume k (1+ x)))))
      (:shallow
       (sb-effects::handle-shallow
           (unwind-protect
                (list (sb-effects::perform 'suspend-once)
                      (sb-effects::perform 'deliver 41))
             (incf *handoff-cleanups*))
         (suspend-once (k) k)
         (deliver (k x) (sb-effects::resume-with k (- x)))))))

  (with-test (:name :delayed-clause-tables)
    (let* ((*handoff-cleanups* 0)
           (deep (park-clause-table :deep))
           (other (park-clause-table :deep))
           (shallow (park-clause-table :shallow)))
      (flet ((table (k)
               (sb-effects::boundary-clauses
                (sb-effects::parked-boundary k))))
        (assert (null (table shallow)))
        (assert (not (eq (table deep) (table other))))
        (assert (not (eq (table deep) sb-effects::*cached-clause-table*)))
        (sb-sys:scrub-control-stack)
        (gc :full t)
        (assert (eq :cancelled (sb-effects::cancel other)))
        (assert (= 1 *handoff-cleanups*))
        (dotimes (i 32)
          (assert (= i (sb-effects::handle (sb-effects::perform 'inspect-handler)
                         (deliver (k x) (sb-effects::resume k x))
                         (inspect-handler (k) (sb-effects::resume k i))))))
        (let ((delta (fresh-segment-cons 2)))
          (assert (equal '(:shallow 43)
                         (sb-effects::resume-with shallow :shallow
                           (suspend-once (k) (sb-effects::cancel k))
                           (deliver (k x)
                             (gc :full t)
                             (sb-effects::resume-with k (+ x (car delta))))))))
        (assert (equal '(:deep 42) (sb-effects::resume deep :deep)))
        (assert (= 3 *handoff-cleanups*))
        (assert (zerop (sb-effects::parked-resumption-count)))
        (dolist (spent (list other shallow deep))
          (assert (handler-case (progn (sb-effects::cancel spent) nil)
                    (sb-effects::consumed-resumption () t)))))))

  (with-test (:name :closure-clause-in-deep-handoff)
    ;; A retained deep clause can close over its installer's variables.
    (let* ((marker (fresh-segment-cons :marker))
           (k (sb-effects::handle
                  (progn (sb-effects::perform 'suspend-once)
                         (sb-effects::perform 'deliver :live))
                (suspend-once (k) k)
                (deliver (k x) (sb-effects::resume k (cons x marker))))))
      (assert (= 1 (sb-effects::parked-resumption-count)))
      (gc :full t)
      (assert (equal (cons :live marker) (sb-effects::resume k nil)))
      (assert (zerop (sb-effects::parked-resumption-count)))))

  (with-test (:name :parked-ownership-and-retry)
    (let* ((parent (segment-bounds))
           (k (park-segment)))
      (assert
       (sb-thread:join-thread
        (sb-thread:make-thread
         (lambda ()
           (assert (zerop (sb-effects::parked-resumption-count)))
           (handler-case (progn (sb-effects::cancel k) nil)
             (sb-effects::wrong-resumption-thread () t))))))
      (assert (handler-case (sb-sys:without-gcing (sb-effects::resume k nil))
                (sb-effects::effect-barrier () t)))
      (assert (= 1 (sb-effects::parked-resumption-count)))
      (assert (eq :owner (sb-effects::resume k :owner)))
      (assert (equal parent (segment-bounds)))
      ;; Reusing a native address or even the same operation must not
      ;; let a spent object pick up a later suspension.
      (dotimes (i 200)
        (let ((fresh (park-segment)))
          (assert (handler-case (progn (sb-effects::resume k nil) nil)
                    (sb-effects::consumed-resumption () t)))
          (if (evenp i)
              (assert (= i (sb-effects::resume fresh i)))
              (assert (eq :cancelled (sb-effects::cancel fresh)))))
        (assert (zerop (sb-effects::parked-resumption-count)))
        (assert (equal parent (segment-bounds))))))

  (with-test (:name :parked-storage-unbounded)
    (let ((parent (segment-bounds)) (handles nil))
      (unwind-protect
           (progn
             (dotimes (i 200)
               (push (park-segment) handles))
             (assert (= (length handles) (sb-effects::parked-resumption-count)))
             (gc :full t)
             (assert (eq :cancelled (sb-effects::cancel (pop handles))))
             (push (park-segment) handles))
        (mapc #'sb-effects::cancel handles))
      (assert (zerop (sb-effects::parked-resumption-count)))
      (assert (equal parent (segment-bounds)))))

  (with-test (:name :stack-cache-stale-token)
    (let* ((first (park-segment))
           (address (sixth (segment-bounds)))
           (old (parked-token first)))
      (assert (eq :cancelled (sb-effects::cancel first)))
      (let* ((cached (cached-stack-address)) (next (park-segment)))
        (unless (zerop cached)
          (assert (= cached address (sixth (segment-bounds)))))
        (assert (/= old (parked-token next)))
        (assert (zerop (sb-effects::%can-park old)))
        (assert (zerop (sb-effects::%attach old)))
        (assert (handler-case (progn (sb-effects::resume first nil) nil)
                  (sb-effects::consumed-resumption () t)))
        (assert (eq :fresh (sb-effects::resume next :fresh))))))

  (with-test (:name :stack-segment-token-rotation)
    ;; A second suspension on the same live bridge must also invalidate
    ;; the first token, even before we retire and recycle the mapping.
    (let (previous)
      (assert (equal '(1 2)
                     (sb-effects::handle
                         (list (sb-effects::perform 'suspend-once)
                               (sb-effects::perform 'suspend-once))
                       (suspend-once (k)
                         (let ((token (sb-effects::boundary-token
                                       (cdr (assoc k sb-effects::*resumptions*)))))
                           (cond (previous
                                  (assert (/= previous token))
                                  (assert (zerop (sb-effects::%attach previous)))
                                  (sb-effects::resume k 2))
                                 (t
                                  (setf previous token)
                                  (sb-effects::resume k 1))))))))))

  (with-test (:name :stack-cache-burst)
    ;; A burst of finished stacks is kept for the next burst.
    (flet ((burst ()
             (let* ((ks (loop repeat 8 collect (park-segment)))
                    (addresses (mapcar (lambda (k)
                                         (sb-kernel:get-lisp-obj-address
                                          (sb-effects::parked-boundary k)))
                                       ks)))
               (mapc #'sb-effects::cancel ks)
               addresses)))
      (let ((first (burst)))
        (unless (zerop (cached-stack-address))
          (assert (null (set-exclusive-or first (burst))))))))

  (with-test (:name :parked-segment-released)
    ;; While the first child is parked, retire enough siblings to fill
    ;; the cache. Completing the first must unmap it, leaving the cached
    ;; siblings untouched. Probe through the kernel.
    (multiple-value-bind (reader writer) (sb-unix:unix-pipe)
      (unwind-protect
           (dotimes (i 20)
             (let* ((k (park-segment))
                    (address (sb-sys:int-sap (sixth (segment-bounds))))
                    ;; More than the cache keeps, so that it is full.
                    (others (loop repeat 40 collect (park-segment))))
               (assert (zerop (cached-stack-address)))
               (mapc #'sb-effects::cancel others)
               (assert (eql 1 (sb-unix:unix-write writer address 0 1)))
               (let ((cached (cached-stack-address)))
                 (assert (/= cached (sb-sys:sap-int address)))
                 (if (evenp i) (sb-effects::cancel k) (sb-effects::resume k nil))
                 (assert (= cached (cached-stack-address))))
               (multiple-value-bind (count errno) (sb-unix:unix-write writer address 0 1)
                 (assert (and (null count) (= errno sb-posix:efault))))))
        (sb-unix:unix-close reader)
        (sb-unix:unix-close writer))))

  (with-test (:name :stack-cache-owner-exit)
    (let* ((parent (cached-stack-address))
           (other (sb-thread:join-thread
                   (sb-thread:make-thread
                    (lambda ()
                      (assert (zerop (cached-stack-address)))
                      (sb-effects::cancel (park-segment))
                      (cached-stack-address))))))
      ;; JOIN-THREAD can see the Lisp result before native teardown.
      (sb-sys:without-interrupts (sb-thread::%dispose-thread-structs))
      (assert (= parent (cached-stack-address)))
      (unless (zerop other)
        (assert (/= parent other))
        (multiple-value-bind (reader writer) (sb-unix:unix-pipe)
          (unwind-protect
               (multiple-value-bind (count errno)
                   (sb-unix:unix-write writer (sb-sys:int-sap other) 0 1)
                 (assert (and (null count) (= errno sb-posix:efault))))
            (sb-unix:unix-close reader)
            (sb-unix:unix-close writer))))))

  (with-test (:name :parked-core-save)
    (let ((k (park-segment)))
      (with-scratch-file (file "core")
        (assert (handler-case (sb-ext:save-lisp-and-die file)
                  (error (c) (search "inactive stacks" (princ-to-string c)))))
        (assert (not (probe-file file))))
      (assert (eq :cancelled (sb-effects::cancel k)))))

  (defvar *segment-exits* nil)
  (defun leave-parked-segment ()
    (sb-effects::handle
        (unwind-protect (sb-effects::perform 'suspend-once)
          (push sb-thread:*current-thread* *segment-exits*))
      (suspend-once (k) k)))

  (with-test (:name :parked-owner-exit)
    (setf *segment-exits* nil)
    (let* ((owner (sb-thread:make-thread
                   (lambda ()
                     ;; Drop the first handle and let the second escape.
                     (leave-parked-segment)
                     (gc :gen 0)
                     (leave-parked-segment))))
           (k (sb-thread:join-thread owner)))
      (assert (equal *segment-exits* (list owner owner)))
      (assert (handler-case (progn (sb-effects::resume k nil) nil)
                (sb-effects::wrong-resumption-thread () t)))
      (setf *segment-exits* nil))))

#+sb-effects
(eval-when (:compile-toplevel :load-toplevel :execute)
  (require :sb-sprof))

#+sb-effects
(with-test (:name :parked-concurrent-transfers)
  (let ((parent (segment-bounds))
        (owner sb-thread:*current-thread*)
        (ready (sb-thread:make-semaphore))
        (delivered (sb-thread:make-semaphore)))
    ;; Race collections, SIGPROF and thread interruptions against the
    ;; switches. Keep one child parked across every remote collection.
    ;; Signal delivery inside the masked exchange must wait for a
    ;; coherent stack. No assertion depends on a particular sample rate.
    (sb-sprof:with-profiling (:mode :time :sample-interval 0.001 :reset t)
      (let* ((anchor (park-segment))
             (sender
               (sb-thread:make-thread
                (lambda ()
                  (assert (sb-thread:wait-on-semaphore ready :timeout 10))
                  (dotimes (i 8)
                    (sb-thread:interrupt-thread
                     owner (lambda () (sb-thread:signal-semaphore delivered)))
                    (gc :gen 0))))))
        (sb-thread:signal-semaphore ready)
        (dotimes (i 100)
          (let ((k (park-segment)))
            (if (evenp i)
                (assert (= i (sb-effects::resume k i)))
                (assert (eq :cancelled (sb-effects::cancel k))))))
        (sb-thread:join-thread sender)
        (dotimes (i 8)
          (assert (sb-thread:wait-on-semaphore delivered :timeout 10)))
        (assert (eq :restored (sb-effects::resume anchor :restored)))))
    (sb-sprof:reset)
    (assert (zerop (sb-effects::parked-resumption-count)))
    (assert (equal parent (segment-bounds)))))

;;; The debugger's view of attached stacks.
#+sb-effects
(progn
  (declaim (notinline caller-fp))
  (defun caller-fp () (sb-di::frame-pointer (sb-di:top-frame)))

  (defun pc-function-name (pc)
    (let ((code (sb-di::code-header-from-pc pc)))
      (assert code)
      (sb-di:debug-fun-name
       (sb-di::debug-fun-from-pc code (sb-di::code-pc-offset pc code) nil))))

  ;; The functions that resumed each stack, from the one holding FP out
  ;; to the thread's first stack.
  (defun resumer-chain (fp)
    (loop repeat 100
          collect (multiple-value-bind (caller pc) (sb-di::resumer-frame fp)
                    (unless caller (loop-finish))
                    (assert (sb-di::attached-stack-pointer-valid-p caller))
                    (setf fp caller)
                    (pc-function-name pc))))

  (defun in-segment (thunk)
    (sb-thread::call-with-stack-segment :deep thunk))

  (with-test (:name :resumer-frame-first-stack)
    (let ((fp (caller-fp)))
      (assert (null (sb-di::resumer-frame fp)))
      (assert (not (sb-di::attached-stack-pointer-valid-p fp)))
      (assert (null (sb-thread:join-thread
                     (sb-thread:make-thread
                      (lambda () (sb-di::resumer-frame (caller-fp)))))))))

  (with-test (:name :resumer-frame-one-stack)
    (let ((outer (caller-fp)) inner)
      (in-segment
       (lambda ()
         (setf inner (caller-fp))
         (assert (equal '(sb-effects::%start) (resumer-chain inner)))
         ;; The waiting stack is live up to where it switched.
         (assert (sb-di::attached-stack-pointer-valid-p outer))
         (assert (null (sb-di::resumer-frame outer)))
         (dolist (bad (list (sb-sys:int-sap 0)
                            (sb-sys:sap+ outer 1)
                            (sb-sys:sap+ outer (* 1024 1024))
                            ;; The running stack is not an attached one.
                            inner
                            (sb-sys:int-sap (sb-kernel:get-lisp-obj-address (list 1)))))
           (assert (not (sb-di::attached-stack-pointer-valid-p bad))))
         (assert (null (sb-di::resumer-frame (sb-sys:int-sap 0))))))
      ;; Nothing is attached once the computation has finished.
      (assert (not (sb-di::attached-stack-pointer-valid-p outer)))
      (assert (not (sb-di::attached-stack-pointer-valid-p inner)))
      (assert (null (sb-di::resumer-frame inner)))))

  (with-test (:name :resumer-frame-nested-stacks)
    (let (first second)
      (in-segment
       (lambda ()
         (setf first (caller-fp))
         (in-segment
          (lambda ()
            (setf second (caller-fp))
            (in-segment
             (lambda ()
               (let ((third (caller-fp)))
                 (assert (equal '(sb-effects::%start sb-effects::%start sb-effects::%start)
                                (resumer-chain third)))
                 (assert (= 2 (length (resumer-chain second))))
                 (assert (= 1 (length (resumer-chain first))))
                 ;; Each link lands on the stack beneath.
                 (let ((caller (sb-di::resumer-frame third)))
                   (assert (sb-sys:sap< first second))
                   (assert (= 2 (length (resumer-chain caller)))))
                 (dotimes (i 1000)
                   (when (zerop (mod i 100)) (gc))
                   (assert (= 3 (length (resumer-chain third))))))))))))))

  (sb-effects:deffect debug-pause ())

  (declaim (notinline resume-elsewhere))
  (defun resume-elsewhere (k) (list (sb-effects:resume k nil)))

  (with-test (:name :resumer-frame-follows-resumer)
    (let* (before after
           (k (sb-effects:handle
                  (progn (setf before (resumer-chain (caller-fp)))
                         (sb-effects:perform 'debug-pause)
                         (setf after (resumer-chain (caller-fp)))
                         :done)
                (debug-pause (k) k))))
      (assert (equal '(sb-effects::%start) before))
      (assert (equal '(:done) (resume-elsewhere k)))
      (assert (equal '(sb-effects::%attach-parked) after))))

  (with-test (:name :resumer-frame-in-clause)
    ;; A clause runs on its driver's stack. The suspended computation is
    ;; on no call chain.
    (let (child)
      (assert (eq :seen
                  (sb-effects:handle
                      (progn (setf child (caller-fp))
                             (sb-effects:perform 'debug-pause))
                    (debug-pause (k)
                      (assert (null (sb-di::resumer-frame (caller-fp))))
                      (assert (not (sb-di::attached-stack-pointer-valid-p child)))
                      (assert (null (sb-di::resumer-frame child)))
                      (sb-effects:cancel k)
                      :seen))))
      (in-segment
       (lambda ()
         (sb-effects:handle (sb-effects:perform 'debug-pause)
           (debug-pause (k)
             (assert (equal '(sb-effects::%start) (resumer-chain (caller-fp))))
             (sb-effects:resume k nil))))))))

;;; The statistical profiler follows a sample taken inside a handled
;;; computation into the frames that resumed it.
#+sb-effects
(progn
  (sb-effects:deffect prof-pause ())
  (sb-effects:deffect prof-other ())
  (declaim (notinline prof-work prof-inner prof-outer prof-switches))
  (defun prof-work (n)
    (declare (optimize (debug 2)))
    (let ((s 0))
      (dotimes (i n) (setf s (logxor s (sxhash (* i 7)))))
      s))
  (defun prof-inner (n)
    (list (values
           (sb-effects:handle
               (list (values (sb-effects:handle (prof-work n)
                               (prof-pause (k) (sb-effects:resume k)))))
             (prof-pause (k) (sb-effects:resume k))))))
  (defun prof-outer (n) (list (prof-inner n)))

  ;; A report is what turns the raw samples into traces.
  (defun aggregate-samples ()
    (let ((*standard-output* (make-broadcast-stream)))
      (sb-sprof:report :type :flat)))

  (defun trace-names (trace)
    (let (names)
      (sb-sprof::map-trace-pc-locs
       (lambda (info pc)
         (declare (ignore pc))
         (when (typep info 'sb-di::compiled-debug-fun)
           (push (sb-di:debug-fun-name info) names)))
       trace)
      names))

  (with-test (:name :profiler-follows-resumer :skipped-on :interpreter)
    (let ((inside 0) (complete 0))
      (sb-sprof:with-profiling (:mode :cpu :sample-interval 0.002 :reset t)
        (prof-outer 30000000))
      (aggregate-samples)
      (sb-sprof:map-traces
       (lambda (thread trace)
         (declare (ignore thread))
         (let ((names (trace-names trace)))
           (when (member 'prof-work names)
             (incf inside)
             ;; The caller comes after both handlers, innermost first.
             (when (member 'prof-outer (member 'prof-inner (member 'prof-work names)))
               (incf complete)))))
       sb-sprof::*samples*)
      (sb-sprof:reset)
      (assert (plusp inside))
      ;; A sample can land where the frame is not yet set up.
      (assert (>= complete (* 0.9 inside)))))

  ;; Samples race the stack switches themselves: entering, suspending,
  ;; resuming, forwarding through a nested handler, and unwinding.
  (defun prof-switches (n)
    (let ((sum 0))
      (dotimes (i n sum)
        (incf sum
              (sb-effects:handle
                  (+ (sb-effects:handle
                         (+ (sb-effects:perform 'prof-pause)
                            (sb-effects:perform 'prof-pause)
                            (catch 'out
                              (sb-effects:handle (throw 'out 1)
                                (prof-pause (k) (sb-effects:resume k 0)))))
                       (prof-other (k) (sb-effects:resume k 0)))
                     (progn (prof-work 50) 0))
                (prof-pause (k) (sb-effects:resume k 1)))))))

  (with-test (:name :profiler-during-stack-switches)
    (let ((parked (sb-effects::parked-resumption-count)))
      (sb-sprof:with-profiling (:mode :cpu :sample-interval 0.0002 :reset t)
        (assert (= (* 3 20000) (prof-switches 20000))))
      (aggregate-samples)
      (assert (plusp (let ((n 0))
                       (sb-sprof:map-traces (lambda (thread trace)
                                              (declare (ignore thread trace))
                                              (incf n))
                                            sb-sprof::*samples*)
                       n)))
      (sb-sprof:reset)
      (assert (= parked (sb-effects::parked-resumption-count))))))
