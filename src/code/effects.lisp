;;;; One-shot effect handlers on native stack segments.

(in-package "SB-EFFECTS")

(define-alien-routine ("call_on_stack_segment" %start) unsigned-long
  (entry unsigned-long))
(define-alien-routine ("suspend_stack_segment" %suspend) int)
(define-alien-routine ("resume_stack_segment" %attach) unsigned-long
  (token unsigned-long))
(define-alien-routine ("return_stack_segment" %return-stack) void)
(define-alien-routine ("release_stack_segment" %release-stack) int
  (token unsigned-long))
(define-alien-routine ("stack_segment_can_park" %can-park) unsigned-long
  (token unsigned-long))
(define-alien-routine ("stack_segment_disown" %disown) int
  (token unsigned-long))
(define-alien-routine ("resume_parked_stack_segment" %attach-parked) unsigned-long
  (bridge unsigned-long) (token unsigned-long))

(define-condition unhandled-effect (control-error)
  ((operation :initarg :operation :reader effect-operation)
   (arguments :initarg :arguments :reader effect-arguments))
  (:report (lambda (c stream)
             (format stream "No handler for effect ~S." (effect-operation c)))))
(define-condition effect-barrier (control-error) ())
(define-condition unsafe-resumption-escape (effect-barrier) ()
  (:report (lambda (c stream)
             (declare (ignore c))
             (format stream "This computation cannot outlive its handler, ~
                             and the clause returned without using its ~
                             resumption."))))
(define-condition consumed-resumption (control-error) ())
(define-condition wrong-resumption-thread (control-error) ())
(define-condition wrong-resumption-mode (control-error) ())

;; Keep the checked argument count with the operation, once per definition.
;; The driver must copy exactly this many slots from the suspended frame.
(defstruct (effect-definition (:constructor make-effect-definition (name arity)))
  (name nil :type symbol :read-only t)
  (arity 0 :type index :read-only t))

(defvar *effect-definitions* (make-hash-table :test 'eq :synchronized t))

(defun %declare-effect (name arity)
  (let ((definition (sb-ext:with-locked-hash-table (*effect-definitions*)
                      (or (gethash name *effect-definitions*)
                          (setf (gethash name *effect-definitions*)
                                (make-effect-definition name arity))))))
    (unless (= (effect-definition-arity definition) arity)
      (error "Effect ~S already has arity ~D." name (effect-definition-arity definition))))
  name)

(defun check-arity (name count)
  (let ((definition (gethash name *effect-definitions*)))
    (unless definition (error "Unknown effect ~S." name))
    (unless (= (effect-definition-arity definition) count)
      (error "Effect ~S expects ~D arguments, got ~D."
             name (effect-definition-arity definition) count))
    definition))

(eval-when (:compile-toplevel :load-toplevel :execute)
  (defun check-parameters (parameters)
    (unless (and (proper-list-p parameters)
                 (every (lambda (var)
                          (and (symbolp var) (not (constantp var))
                               (not (member var lambda-list-keywords))))
                        parameters)
                 (= (length parameters) (length (remove-duplicates parameters))))
      (error "Expected distinct required parameters, got ~S." parameters))))

(defmacro deffect (name parameters)
  (check-type name symbol)
  (check-parameters parameters)
  `(eval-when (:compile-toplevel :load-toplevel :execute)
     (%declare-effect ',name ,(length parameters))))

;; Without an IR1 proof (including interpreted code), a handle may escape.
(defun %stack-resumption-p (clause)
  (declare (ignore clause))
  nil)

;; Validate the syntax during expansion and the operation arities when
;; installing the clauses, before switching stacks or consuming a handle.
(eval-when (:compile-toplevel :load-toplevel :execute)
  (defun expand-clauses (clauses)
    (let (names checks functions)
      (dolist (clause clauses)
        (destructuring-bind (name parameters &body body) clause
          (check-type name symbol)
          (when (member name names) (error "Duplicate effect clause ~S." name))
          (push name names)
          (check-parameters parameters)
          (unless parameters (error "Missing resumption parameter for ~S." name))
          (push `(check-arity ',name ,(1- (length parameters))) checks)
          (push `(lambda ,parameters ,@body) functions)))
      ;; The key is a literal (operation . stackp), shared across calls.
      ;; A singleton passes the key and function separately on entry
      ;; and on replacement. Store larger sets directly in their final
      ;; slots. Passing all the functions as a group can leave stale
      ;; roots in the installing frame after a shallow capture.
      (with-unique-names (table)
        (flet ((entry (name function &optional index)
                 (with-unique-names (fn)
                   (let ((key `(if (%stack-resumption-p ,fn) '(,name . t) '(,name))))
                     `(let ((,fn ,function))
                        ,(if index
                             `(setf (svref ,table ,index) ,key
                                    (svref ,table ,(1+ index)) ,fn)
                             `(values ,key ,fn)))))))
          `(progn
             ,@(nreverse checks)
             ,(cond ((null functions) nil)
                    ((null (cdr functions)) (entry (car names) (car functions)))
                    (t
                     `(let ((,table (acquire-clause-table ,(* 2 (length names)))))
                        ,@(loop for name in (nreverse names)
                                for function in (nreverse functions)
                                for i from 0 by 2 collect (entry name function i))
                        ,table)))))))))

;; A replacement can outlive RESUME-WITH's frame on a tail transfer.
;; Keep one spare boxed vector per thread. Only an unattached, completely
;; cleared vector may be in the cache. A NIL key ends a shorter table.
(defun acquire-clause-table (count)
  (declare (type index count))
  #+system-tlabs
  (when (%instancep (sb-vm:thread-current-arena))
    (error 'effect-barrier))
  (let ((spare (without-interrupts (shiftf *cached-clause-table* nil))))
    (if (and spare (>= (length (the simple-vector spare)) count))
        spare
        (make-array count :initial-element nil))))

(declaim (inline make-boundary))
(defstruct (boundary (:constructor make-boundary (parent mode clauses &optional single-clause)))
  parent mode clauses may-park
  ;; The outstanding handle, :CLAIMED during attachment, or NIL.
  ;; NEXT and PREVIOUS link only live parked segments. A parked
  ;; boundary is PUBLISHED once the driver that owned it has left: it
  ;; is then on the thread's list, and whoever resumes it owns it.
  parked next previous published
  ;; With a single clause, CLAUSES holds just its key.
  single-clause
  ;; Only the driver sees the native token. The handle identifies one
  ;; particular suspension, even when the same native address is reused.
  ;; BRIDGE is the native record's address while parked.
  token bridge operation
  ;; Borrowed from PERFORM's live control frame until clause dispatch.
  argument-context
  input input-kind
  ;; One descriptor, or a borrowed &MORE area on a completed child.
  results
  ;; NIL while running, a normal result count, :CANCELLED or a case exit.
  exit
  ;; The number of drivers that run this computation without owning it:
  ;; each RESUME made while the owning driver is still there. Such a
  ;; driver can sit on another stack and be suspended there, with this
  ;; computation waiting for its reply. An owner that leaves in the
  ;; meantime marks the boundary ORPHANED instead of unwinding the
  ;; computation under them, and the last of them to leave owns it.
  (borrowers 0 :type fixnum)
  orphaned
  ;; While this stack is suspended in the middle of forwarding an
  ;; operation, the boundary of the computation that performed it. That
  ;; one is suspended too, and is part of the same suspended computation.
  inner)

(declaim (inline find-clause))
(defun find-clause (operation boundary)
  (let ((single (boundary-single-clause boundary))
        (clauses (boundary-clauses boundary)))
    (cond (single
           (when (eq operation (car clauses)) (values single (cdr clauses))))
          (clauses
           (loop for i below (length (the simple-vector clauses)) by 2
                 for key = (svref clauses i) while key
                 when (eq operation (car key))
                   return (values (svref clauses (1+ i)) (cdr key)))))))

(defun release-clause-table (table)
  (declare (type simple-vector table))
  ;; ARM64 scans dead argument slots too. Clear the functions even if
  ;; a driver frame still holds the vector or the cache is occupied.
  (loop for i below (length table) by 2 while (svref table i)
        do (setf (svref table i) nil (svref table (1+ i)) nil))
  (without-interrupts
    (when (or (not *cached-clause-table*)
              (> (length table) (length (the simple-vector *cached-clause-table*))))
      (setf *cached-clause-table* table))))

(declaim (inline detach-clauses))
(defun detach-clauses (boundary)
  (let ((table (shiftf (boundary-clauses boundary) nil)))
    (when (and table (not (shiftf (boundary-single-clause boundary) nil)))
      (release-clause-table table))))

;; A resumption names one suspension of one computation. It is an
;; ordinary object, so the printer, DESCRIBE and the inspector show what
;; it waits on. A handle proven to stay in its clause has dynamic extent.
;; BOUNDARY-ADDRESS locates the handler record while the handle can
;; still be used, and is zero once it is spent. The record lives on the
;; computation's own stack, which stays mapped exactly that long. Keep
;; the untagged address, which reads as a fixnum, and never a pointer
;; from the heap into a stack. A raw slot would rule out dynamic extent.
;; Only the owner thread may follow it.
(declaim (inline make-resumption))
(defstruct (resumption (:constructor make-resumption (owner operation boundary-address))
                       (:copier nil))
  (owner nil :type sb-thread:thread :read-only t)
  (operation nil :type symbol :read-only t)
  (boundary-address 0 :type fixnum))

(declaim (inline boundary-address resumption-boundary))
(defun boundary-address (boundary)
  (%make-lisp-obj (- (get-lisp-obj-address boundary) sb-vm:instance-pointer-lowtag)))
(defun resumption-boundary (k)
  (let ((address (resumption-boundary-address k)))
    (unless (eql address 0)
      (%make-lisp-obj (+ (get-lisp-obj-address address) sb-vm:instance-pointer-lowtag)))))

(defvar *resumptions* nil)

;; ARM64 full calls start a new frame at the caller's CSP. A compiled
;; tail call reuses that frame, even through a chain of helper functions.
;; Only the innermost clause can hand dispatch back to its own driver.
;; This is a dynamic witness, never a saved address in a resumption.
(defvar *clause-frame* nil)

;; Each link points into a live segment, independently rooted by the
;; native inactive stack list. Unlink before retirement, even if the user
;; has dropped the last reference.
(defun parked-resumption-count ()
  (loop for b = *parked-resumptions* then (boundary-next b) while b count t))

(defun parked-boundary (k)
  (let ((b (resumption-boundary k)))
    (when (and b (eq (boundary-parked b) k)) b)))

(defun unpark-boundary (boundary)
  ;; The child could have consumed a sibling during attachment, so use
  ;; the links as they are now.
  (let ((next (boundary-next boundary))
        (previous (boundary-previous boundary)))
    ;; A handle can be used before its boundary is on the list.
    (when (boundary-published boundary)
      (if previous
          (setf (boundary-next previous) next)
          (setf *parked-resumptions* next))
      (when next (setf (boundary-previous next) previous)))
    (setf (boundary-next boundary) nil (boundary-previous boundary) nil
          (boundary-published boundary) nil
          (boundary-parked boundary) nil)))

(defun resumption-state (resumption)
  "Return :CONSUMED once RESUMPTION has been used. On its owner thread
return :ACTIVE while its clause can still resume it directly, or
:SUSPENDED when its computation outlived that clause. On any other
thread return :LIVE for both."
  (declare (type resumption resumption))
  (cond ((eql 0 (resumption-boundary-address resumption)) :consumed)
        ((neq (resumption-owner resumption) sb-thread:*current-thread*) :live)
        ((parked-boundary resumption) :suspended)
        (t :active)))

(defmethod print-object ((resumption resumption) stream)
  (print-unreadable-object (resumption stream :type t :identity t)
    (format stream "~S ~(~A~)" (resumption-operation resumption)
            (resumption-state resumption))))

;; A boundary appears as an argument in backtraces. Its links to other
;; parked boundaries are circular, and its slots are internal.
(defmethod print-object ((boundary boundary) stream)
  (print-unreadable-object (boundary stream :type t :identity t)
    (format stream "~(~A~)" (boundary-mode boundary))))

;; The native tokens of the stacks that make up K's suspended
;; computation, starting with the one that performed the operation K
;; answers. NIL once K is consumed.
(defun resumption-stack-tokens (k)
  (unless (typep k 'resumption)
    (error 'type-error :datum k :expected-type 'resumption))
  ;; Another thread's stacks can go away at any time.
  (unless (eq (resumption-owner k) sb-thread:*current-thread*)
    (error 'wrong-resumption-thread))
  (let ((boundary (or (cdr (assoc k *resumptions*)) (parked-boundary k)))
        (tokens nil))
    (loop while boundary
          do (push (boundary-token boundary) tokens)
             (setf boundary (boundary-inner boundary)))
    tokens))

(defun list-resumptions ()
  "Return the suspended resumptions of the current thread, most recently
suspended first. Each one still has to be resumed, discontinued or
cancelled."
  (without-interrupts
    (loop for b = *parked-resumptions* then (boundary-next b) while b
          for k = (boundary-parked b)
          when (resumption-p k) collect k)))

;; The barrier is T, or a function, where no stack may be suspended
;; and no resumption used: in condition dispatch, a callback or an
;; interruption. In the cleanup of a nonlocal exit only the unwinding
;; stack must not be suspended. Its barrier is the boundary of that
;; stack, or :ROOT. Computations started or resumed by the cleanup
;; suspend and finish as usual, short of that boundary.
(declaim (inline barrier-closed-p))
(defun barrier-closed-p ()
  (let ((barrier sb-thread::*effect-capture-barrier*))
    (or (eq barrier t) (functionp barrier))))

(defun cleanup-barrier ()
  (if (barrier-closed-p)
      sb-thread::*effect-capture-barrier*
      (or *boundary* :root)))

;; A resumption must be used exactly once. Nothing proves that a parked
;; computation is independent of the frames that return before it runs
;; again. As for any DYNAMIC-EXTENT object, referring to stack data of a
;; frame that has returned is undefined. Only the driver's own state is
;; checked here.
(defun can-park-p (boundary)
  (and (boundary-may-park boundary)
       (not (barrier-closed-p))
       (not (typep sb-thread:*current-thread* 'sb-thread::foreign-thread))
       (let ((bridge (%can-park (boundary-token boundary))))
         (unless (zerop bridge)
           (setf (boundary-bridge boundary) bridge)))))

(defun publish-boundary (boundary)
  (unless (boundary-published boundary)
    (let ((next *parked-resumptions*))
      (when next (setf (boundary-previous next) boundary))
      (setf (boundary-next boundary) next
            (boundary-previous boundary) nil
            (boundary-published boundary) t
            *parked-resumptions* boundary))))

(defun park-resumption (k boundary)
  ;; Only the owning driver's final guard can publish this handoff.
  ;; Until then the owner is still there, and a RESUME of K borrows.
  (setf (boundary-parked boundary) k))

;; A driver's cluster heads can point into its control stack. Lend them
;; to the child through unshadowed TLS slots for just this attachment,
;; never through a heap pointer in the saved boundary.
(defmacro with-parent-clusters (&body body)
  `(let ((sb-kernel::*effect-handler-parents*
           (cons (cons *boundary* *handler-clusters*) sb-kernel::*effect-handler-parents*))
         (sb-kernel::*effect-restart-parents*
           (cons (cons *boundary* *restart-clusters*) sb-kernel::*effect-restart-parents*)))
     (declare (dynamic-extent sb-kernel::*effect-handler-parents*
                              sb-kernel::*effect-restart-parents*))
     ,@body))

;; HANDLER-BIND and RESTART-BIND functions run at the signaling site.
;; Only a generated HANDLER-CASE or RESTART-CASE exit calls TRANSFER,
;; before touching the destination's frame. Its arguments must survive
;; unwinding, including an &REST spine owned by the signaling frame.
(defun call-parent-function (owner function arguments)
  (flet ((transfer ()
           ;; A boundary can live on a stack. Relay the number of
           ;; intervening drivers, never its address in a heap list.
           (let ((depth (loop for b = (boundary-parent *boundary*) then (boundary-parent b)
                              until (eq b owner) count t)))
             (throw *boundary* (list depth function (copy-list arguments))))))
    (declare (dynamic-extent #'transfer))
    (let ((sb-thread::*effect-capture-barrier* #'transfer))
      (apply function arguments))))

;; A THROW, RETURN-FROM or GO can name a target on the stack of an
;; enclosing driver. The assembly routines trap when the running stack
;; does not own the target. Ask the runtime which attached stack does,
;; unwind every segment in between through its private catch, as a case
;; exit does, and complete the exit there. Return when no attached
;; stack owns the target, so the caller signals the usual error without
;; unwinding anything.
(define-alien-routine ("stack_segment_catch_depth" %catch-depth) int
  (tag unsigned-long))
(define-alien-routine ("stack_segment_block_depth" %block-depth) int
  (block unsigned-long))

(defun throw-values (tag &rest values)
  (throw tag (values-list values)))

;; A block address is word aligned, and so reads as a fixnum. An exit
;; with a count of zero passes one word through to the entry point. It
;; is the value itself for a single-value block and ignored otherwise.
(defun unwind-values (block single &more context count)
  (if (zerop count)
      (sb-c::%unwind (%make-lisp-obj block) single 0)
      (sb-c::%unwind (%make-lisp-obj block) context count)))

(defun relay-exit (kind target context)
  (declare (type (member :throw :unwind) kind))
  (when *boundary*
    (let ((depth (if (eq kind :throw)
                     (with-pinned-objects (target)
                       (%catch-depth (get-lisp-obj-address target)))
                     (%block-depth target))))
      (unless (minusp depth)
        ;; The values are still on the interrupted frame. Copy them
        ;; before unwinding it.
        (let* ((start (sb-vm:context-register context sb-vm::r9-offset))
               (count (ash (sb-vm:context-register context sb-vm::nargs-offset)
                           (- sb-vm:n-fixnum-tag-bits)))
               (values (loop for i below count
                             collect (sap-ref-lispobj (int-sap start)
                                                      (* i sb-vm:n-word-bytes)))))
          (throw *boundary*
            (if (eq kind :throw)
                (list depth #'throw-values (cons target values))
                ;; With no counted values the start register can hold
                ;; the single value of the exit. Otherwise it is a stack
                ;; address, which is harmless as a descriptor.
                (list depth #'unwind-values
                      (list* target
                             (sb-vm:boxed-context-register context sb-vm::r9-offset)
                             values)))))))))

;; Forward the input unchanged through skipped boundaries. Only PERFORM
;; at the original operation site interprets it as values, ERROR or exit.
(defun request-effect (definition context)
  (let ((here *boundary*))
    (without-interrupts
      (setf (boundary-operation here) definition
            (boundary-argument-context here) context)
      ;; This ordinary alien call is also the resume point. The compiler
      ;; spills descriptors and numeric registers before entering C.
      (let ((status (%suspend)))
        ;; Normally the driver already took the request. A failed switch
        ;; or cancellation before dispatch must also drop the context.
        (when (boundary-operation here)
          (setf (boundary-operation here) nil
                (boundary-argument-context here) nil))
        (when (zerop status) (error 'effect-barrier)))
      (values (boundary-input-kind here) (shiftf (boundary-input here) nil)))))

;; ARM64 puts even the register arguments in contiguous boxed control
;; stack slots for &MORE. PERFORM remains on the suspended stack until
;; the reply arrives. GENCGC updates the slots there, including while
;; the request is forwarded through other suspended handlers.
(defun perform (operation &more context count)
  (let ((definition (check-arity operation count))
        (here *boundary*))
    (loop for boundary = here then (boundary-parent boundary)
          do (unless boundary
               ;; The condition and its argument list may escape PERFORM.
               (error 'unhandled-effect :operation operation
                      :arguments (sb-c:%listify-rest-args context count)))
             ;; Handling at BOUNDARY suspends its stack.
             (when (or (barrier-closed-p)
                       (eq boundary sb-thread::*effect-capture-barrier*)
                       (eq (boundary-input-kind boundary) :cancel))
               (error 'effect-barrier))
          until (find-clause operation boundary))
    (multiple-value-bind (kind input) (request-effect definition (unless (zerop count) context))
      ;; The resumer is still suspended in %RESUME. Copy its boxed
      ;; values here before returning to user code on the child stack.
      (etypecase kind
        ((eql :one) input)
        ((eql 0) (values))
        (index (sb-c:%more-arg-values input 0 kind))
        ((eql :error) (error input))
        ((eql :cancel) (throw here :cancelled))))))

(defun check-resumption (k mode)
  (unless (typep k 'resumption)
    (error 'type-error :datum k :expected-type 'resumption))
  ;; Another thread's stacks can go away at any time. Check the owner
  ;; before following the handle.
  (unless (eq (resumption-owner k) sb-thread:*current-thread*)
    (error 'wrong-resumption-thread))
  ;; The handle must still be live on this thread, active or parked.
  (let* ((entry (assoc k *resumptions*))
         (boundary (or (cdr entry) (parked-boundary k))))
    (unless boundary (error 'consumed-resumption))
    (when (and mode (neq mode (boundary-mode boundary)))
      (error 'wrong-resumption-mode))
    (when (barrier-closed-p) (error 'effect-barrier))
    (values boundary entry)))

(declaim (ftype function dispatch-effect))

;; A parked computation has no current resumer. On a rejected transfer
;; the original token is still live.
(defun record-transfer (boundary status)
  (setf (boundary-parent boundary) nil)
  (setf (boundary-token boundary) status)
  ;; Relay a case exit through each private catch. All intermediate
  ;; cleanups run before the generated jump on the destination stack.
  (let ((exit (boundary-exit boundary)))
    (when (consp exit)
      (destructuring-bind (depth function arguments) exit
        (unless (zerop depth)
          (decf (car exit))
          (throw *boundary* exit))
        ;; Already on the destination stack. Do not relay the exit again.
        (let ((sb-thread::*effect-capture-barrier* t))
          (apply function arguments))))))

;; Only an accepting shallow boundary needs a new table. A deep boundary
;; and all the handlers skipped by forwarding keep their original clauses.
(defun attach-boundary (boundary kind input &optional k entry replacement single)
  (let ((mode (and k (boundary-mode boundary))))
    ;; A clause can install a new handler around RESUME. Unmatched
    ;; operations must reach that handler before the original caller.
    (setf (boundary-input-kind boundary) kind
          (boundary-parent boundary) *boundary*
          (boundary-input boundary) input)
    (when (eq mode :shallow)
      (setf (boundary-clauses boundary) replacement
            (boundary-single-clause boundary) single))
    ;; Remove the key before any resumed code can reenter. Keep a
    ;; parked record linked until native attachment has succeeded.
    (cond (entry (setf (car entry) nil))
          (k (setf (boundary-parked boundary) :claimed)))
    ;; A parked stack can be one of thousands. Go to its record directly.
    (let ((status (with-parent-clusters
                    (if (and k (not entry))
                        (%attach-parked (boundary-bridge boundary) (boundary-token boundary))
                        (%attach (boundary-token boundary))))))
      (unless (zerop status)
        ;; Spent. The record's stack can now go away at any time.
        (when k (setf (resumption-boundary-address k) 0))
        (when (boundary-parked boundary)
          (unpark-boundary boundary)))
      (when (zerop status)
        ;; No transfer occurred. Leave the handle available for a retry.
        (cond (entry (setf (car entry) k))
              (k (setf (boundary-parked boundary) k)))
        (when (eq mode :shallow)
          (detach-clauses boundary))
        (setf (boundary-input-kind boundary) nil
              (boundary-input boundary) nil
              (boundary-parent boundary) nil)
        (error 'effect-barrier))
      status)))

(defun continue-boundary (boundary kind input &optional k)
  (record-transfer boundary (attach-boundary boundary kind input k)))

;; A clause that declines to resume must finish unwinding the computation
;; before its caller (possibly another RESUME) receives its values.
(defun cancel-boundary (boundary)
  (without-interrupts
    (when (and (boundary-token boundary) (not (boundary-parked boundary))
               (not (boundary-exit boundary)))
      (continue-boundary boundary :cancel nil))))

;; Only the installing driver or its delayed successor owns the mapping.
;; A nested RESUME may have finished the child, but the enclosing clause
;; and its unwind guards can still refer to its record. Never touch a
;; segment-owned boundary after %RELEASE-STACK, even on a case exit.
(defun finish-boundary (boundary)
  (if (plusp (boundary-borrowers boundary))
      ;; Every frame above the owner on its own stack is gone, so each
      ;; borrowing driver is on another stack, suspended in the middle
      ;; of a dispatch. The computation now lives and dies with them,
      ;; whatever becomes of the stack that created it. Each of their
      ;; stacks passed the checks of CAN-PARK-P to be left suspended.
      (progn (aver (plusp (%disown (boundary-token boundary))))
             (setf (boundary-orphaned boundary) t))
      (unwind-protect (cancel-boundary boundary)
        (when (boundary-exit boundary)
          (detach-clauses boundary)
          (without-gcing
            (aver (plusp (%release-stack (boundary-token boundary)))))))))

;; The owning driver is done with BOUNDARY. A suspended computation goes
;; on the thread's list, where its next resumer will own it, but only
;; when nothing else still drives it: a published boundary never has
;; borrowers, so a borrower that finds none left and no orphan mark
;; knows that its owner is still there.
(defun leave-boundary (boundary)
  (if (and (boundary-parked boundary) (zerop (boundary-borrowers boundary)))
      (publish-boundary boundary)
      (finish-boundary boundary)))

(defun drain-resumptions ()
  (without-interrupts
    (let ((sb-thread::*effect-capture-barrier* t))
      (loop while *parked-resumptions*
            for boundary = *parked-resumptions*
            for k = (boundary-parked boundary) do
        ;; One failed cleanup must not strand the other parked stacks.
        ;; A successful attachment unlinks K before relaying any exit.
        (unwind-protect
             (handler-case (continue-boundary boundary :cancel nil k)
               (serious-condition (condition)
                 (when (boundary-parked boundary) (error condition))
                 (warn "Error cancelling an effect on thread exit: ~A" condition)))
          (unless (boundary-parked boundary) (finish-boundary boundary)))))))

;; Keep the &MORE frame live across %ATTACH. Its boxed slots are roots
;; on the inactive resumer stack, even when the reply is forwarded.
;; Test the actual callee frame before introducing any local calls.
(declaim (notinline %resume))
(defun %resume (k mode kind &more context count)
  ;; ENTER's WITH-LOCAL-INTERRUPTS was compiled in the original driver's
  ;; policy. Never let a delayed attachment override a new critical section.
  (let ((enabled (and *interrupts-enabled* *allow-with-interrupts*))
        (tailp (and (eq k (caar *resumptions*))
                    (eql *clause-frame* (sap-int (current-fp))))))
    (without-interrupts
      (multiple-value-bind (boundary entry) (check-resumption k mode)
        (when (and (not entry) (not enabled))
          (error 'effect-barrier))
        ;; Shallow replacements follow the user values, so validation
        ;; and closure creation still occur after evaluating the input.
        ;; Never include those last two words in the reply to PERFORM.
        (let* ((replacep (eq mode :shallow))
               (n (if replacep (- count 2) count)))
          (unless (case kind
                    (:values (not (minusp n)))
                    (:error (= n 1))
                    (:cancel (zerop n)))
            (error "Invalid resumption arguments."))
          (let* ((clauses (when replacep (sb-c:%more-arg context n)))
                 (single (when replacep (sb-c:%more-arg context (1+ n))))
                 ;; The owner of an active handle is running its clause.
                 ;; The owner of a parked one is there until it
                 ;; publishes it. Read this before attaching.
                 (borrowing (or entry (not (boundary-published boundary))))
                 (status
                   (cond ((= n 1)
                          (attach-boundary boundary (if (eq kind :error) :error :one)
                                           (sb-c:%more-arg context 0) k entry clauses single))
                         ((eq kind :cancel) (attach-boundary boundary :cancel nil k entry))
                         (t (attach-boundary boundary n (unless (zerop n) context)
                                             k entry clauses single)))))
            ;; A tail call returns to the current driver's unwind guard.
            (when tailp
              (record-transfer boundary status)
              (setf *clause-frame* :redispatch)
              (return-from %resume (values)))
            ;; A successful attachment of a published handle takes over
            ;; the original guard, even if RECORD-TRANSFER relays a
            ;; nonlocal exit. Any other driver only borrows the record.
            (when borrowing (incf (boundary-borrowers boundary)))
            (unwind-protect
                 (progn (record-transfer boundary status)
                        (with-local-interrupts (dispatch-effect boundary)))
              (when borrowing (decf (boundary-borrowers boundary)))
              (cond ((and borrowing (plusp (boundary-borrowers boundary)))
                     ;; A driver that this one started is suspended on
                     ;; another stack with the computation waiting for
                     ;; it. Leave the computation to that driver.
                     nil)
                    ((and borrowing (not (boundary-orphaned boundary)))
                     (cancel-boundary boundary))
                    ;; This driver owns the record, or its owner left
                    ;; while this stack was suspended.
                    (t (setf (boundary-orphaned boundary) nil)
                       (leave-boundary boundary))))))))))

(defun resume (k &more context count)
  "Resume a deep operation with VALUES under its original handler."
  (multiple-value-call #'%resume k :deep :values
    (sb-c:%more-arg-values context 0 count)))

;; Expose direct calls to the handle escape analysis. An indirect call
;; through RESUME still accepts an arbitrary number of values.
(define-compiler-macro resume (k &rest values)
  `(%resume ,k :deep :values ,@values))

(defmacro resume-with (resumption values-form &body clauses)
  (with-unique-names (k table single)
    `(let ((,k ,resumption))
       (multiple-value-call #'%resume ,k :shallow :values ,values-form
         (multiple-value-bind (,table ,single) ,(expand-clauses clauses)
           (values ,table ,single))))))

(declaim (inline discontinue cancel))
(defun %discontinue (k mode condition clauses single)
  ;; Check before claiming K, independently of the caller's safety policy.
  (check-type condition condition)
  (if (eq mode :shallow)
      (%resume k mode :error condition clauses single)
      (%resume k mode :error condition)))

(defun discontinue (k condition)
  "Resume K under its deep handler and signal CONDITION at PERFORM."
  (%discontinue k :deep condition nil nil))

(defmacro discontinue-with (resumption condition &body clauses)
  "Signal CONDITION at PERFORM with replacement shallow CLAUSES."
  (with-unique-names (k input table single)
    `(let ((,k ,resumption) (,input ,condition))
       (multiple-value-bind (,table ,single) ,(expand-clauses clauses)
         (%discontinue ,k :shallow ,input ,table ,single)))))

(defun cancel (k)
  "Unwind K on its owner thread, returning :CANCELLED on a normal unwind."
  (%resume k nil :cancel))

;; A clause that returns without consuming an escaping handle leaves the
;; computation parked, whatever it returns. The holder of the handle must
;; still resume, discontinue or cancel it. Where the computation cannot
;; outlive this driver, the clause must consume the handle itself.
;; Nothing tells where an unconsumed handle went: it may be in a returned
;; list or a global queue. So returning without consuming it is an error
;; here, signalled once the caller's cleanup has unwound the computation
;; and marked the handle consumed. Keep the values rooted on this stack
;; through the clause's cleanup.
(defun clause-values (boundary k &more context count)
  (when (caar *resumptions*)
    (if (can-park-p boundary)
        (park-resumption k boundary)
        (error 'unsafe-resumption-escape)))
  (sb-c:%more-arg-values context 0 count))

(defun dispatch-clause (boundary clause operation context count stackp)
  (let* ((owner sb-thread:*current-thread*)
         (address (boundary-address boundary))
         (temporary (when stackp (make-resumption owner operation address)))
         (k (or temporary (make-resumption owner operation address)))
         (*resumptions* (cons (cons k boundary) *resumptions*)))
    ;; Only the proven constructor has dynamic extent. The lookup entry
    ;; always lives in this frame. Only an escaping handle can move
    ;; into the parked boundary before the driver returns.
    (declare (dynamic-extent temporary *resumptions*))
    (when (eq (boundary-mode boundary) :shallow)
      (detach-clauses boundary))
    (without-interrupts
      (unwind-protect
           (flet ((invoke ()
                    (with-local-interrupts
                      (setf *clause-frame* (sap-int (current-sp)))
                      ;; The call must start at the recorded CSP. Clear
                      ;; the witness here so INVOKE cannot tail-call it.
                      (multiple-value-prog1
                          (if (zerop count)
                              (funcall clause k)
                              (multiple-value-call clause k
                                (sb-c:%more-arg-values context 0 count)))
                        (unless (eq *clause-frame* :redispatch)
                          (setf *clause-frame* nil))))))
             (if stackp
                 (invoke)
                 (multiple-value-call #'clause-values boundary k (invoke))))
        (when (and (caar *resumptions*) (not (boundary-parked boundary)))
          (setf (caar *resumptions*) nil
                (resumption-boundary-address k) 0)
          (cancel-boundary boundary))))))

(defun handler-values (boundary)
  (case (boundary-exit boundary)
    (0 (values))
    (1 (boundary-results boundary))
    (t (sb-c:%more-arg-values (boundary-results boundary) 0
                              (boundary-exit boundary)))))

(defun dispatch-effect (boundary)
  (loop while (boundary-operation boundary)
        for context = (shiftf (boundary-argument-context boundary) nil)
        for definition = (shiftf (boundary-operation boundary) nil)
        do (multiple-value-bind (clause stackp)
               (find-clause (effect-definition-name definition) boundary)
             (if clause
                 (let ((*clause-frame* nil))
                   (block redispatch
                     (return-from dispatch-effect
                       (multiple-value-prog1
                           (dispatch-clause boundary clause
                                            (effect-definition-name definition) context
                                            (effect-definition-arity definition) stackp)
                         (when (eq *clause-frame* :redispatch)
                           (return-from redispatch))))))
                 ;; Forwarding must release its driver frame too.
                 (multiple-value-bind (kind input)
                     (let ((here *boundary*))
                       ;; A backtrace of this stack while it waits
                       ;; continues into the one that performed.
                       (setf (boundary-inner here) boundary)
                       (unwind-protect (request-effect definition context)
                         (setf (boundary-inner here) nil)))
                   (without-interrupts (continue-boundary boundary kind input))))))
  (when (eq (boundary-exit boundary) :cancelled)
    (when (and *boundary* (eq (boundary-input-kind *boundary*) :cancel))
      (throw *boundary* :cancelled))
    (return-from dispatch-effect :cancelled))
  (handler-values boundary))

;; Keep both the boundary and any borrowed &MORE slots live until the
;; driver's final guard releases this segment, even for zero/one value.
(declaim (notinline return-values))
(defun return-values (boundary &more context count)
  (setf (boundary-exit boundary) count)
  (case count
    (0 nil)
    (1 (setf (boundary-results boundary) (sb-c:%more-arg context 0)))
    (t (setf (boundary-results boundary) context)))
  ;; A tail call could overwrite the first two &MORE slots with the
  ;; alien call's saved frame pointer and return PC.
  (%return-stack)
  nil)

;; These bindings belong to the parent and span just the first switch.
;; The child replaces the mode in *STARTING-BOUNDARY* with its own
;; record. No pointer into the installing frame is needed on resumption.
(defvar *starting-boundary*)
(defvar *starting-thunk*)
(defvar *starting-clauses*)
(defvar *starting-single*)

(defun enter-handler ()
  (let ((boundary (make-boundary *boundary* *starting-boundary*
                                 *starting-clauses* *starting-single*))
        (thunk *starting-thunk*))
    (declare (dynamic-extent boundary))
    (setf *starting-boundary* boundary)
    (multiple-value-call #'return-values boundary
      (block normal
        (without-interrupts
          (let ((*boundary* boundary)
                (sb-thread::*stack-segment-mode* (boundary-mode boundary))
                (*handler-clusters* nil)
                (*restart-clusters* nil))
            ;; The boundary is unique for the entire lifetime of its catch.
            (setf (boundary-exit boundary)
                  (catch boundary
                    (return-from normal (with-local-interrupts (funcall thunk)))))))
        ;; Cancellation and relayed case exits have also unwound the
        ;; child's bindings. Only the owning driver may retire this frame.
        (%return-stack)
        (return-from enter-handler nil)))
    ;; Keep the boundary's allocating frame live through both transfers.
    nil))

(defun %run-handler (thunk clauses mode &optional single)
  ;; The native guard would refuse the switch too late. Even a failed
  ;; installation must not put arena storage in the clause table cache.
  #+system-tlabs
  (when (%instancep (sb-vm:thread-current-arena))
    (error 'effect-barrier))
  (let ((enabled (and *interrupts-enabled* *allow-with-interrupts*)))
    (without-interrupts
      (let ((entry #'enter-handler) boundary)
        (unwind-protect
             (progn
               (let ((*starting-boundary* mode) (*starting-thunk* thunk)
                     (*starting-clauses* clauses) (*starting-single* single))
                 (let ((status (with-pinned-objects (entry)
                                 (with-parent-clusters
                                   (allow-with-interrupts
                                     (%start (get-lisp-obj-address entry)))))))
                   (when (zerop status) (error 'effect-barrier))
                   (setf boundary *starting-boundary*)
                   (record-transfer boundary status)))
               ;; A critical section of the installer must not be left
               ;; by a later resumer.
               (setf (boundary-may-park boundary) enabled)
               (with-local-interrupts (dispatch-effect boundary)))
          ;; Also cover exits while forwarding or preparing a clause.
          (cond ((not boundary)
                 (when (and clauses (not single)) (release-clause-table clauses)))
                (t (leave-boundary boundary))))))))

(defmacro handle (computation &body clauses)
  "Run COMPUTATION with CLAUSES automatically reinstated by RESUME.
Each clause receives a resumption followed by the operation's arguments.
A resumption must be used exactly once, with RESUME, DISCONTINUE or
CANCEL. A clause that returns without using its resumption leaves the
computation suspended, and HANDLE returns the clause's values. The
computation keeps its stack until the resumption is used or its thread
exits. Resuming it later returns the values of the next clause that
suspends it, or of COMPUTATION when it finishes. A suspended computation
must not refer to stack-allocated data of a frame that has returned.
When compiled code provably keeps an unused resumption to itself, the
computation may be unwound as soon as the clause returns. Call CANCEL
to run its cleanups at a known point."
  (with-unique-names (thunk table single)
    `(let ((,thunk (lambda () ,computation)))
       (multiple-value-bind (,table ,single) ,(expand-clauses clauses)
         (%run-handler ,thunk ,table :deep ,single)))))

(defmacro handle-shallow (computation &body clauses)
  "Run COMPUTATION until a clause handles an effect. RESUME-WITH supplies
the clauses for the resumed computation. The rules of HANDLE for using
a resumption apply."
  (with-unique-names (thunk table single)
    `(let ((,thunk (lambda () ,computation)))
       (multiple-value-bind (,table ,single) ,(expand-clauses clauses)
         (%run-handler ,thunk ,table :shallow ,single)))))

(defun sb-thread::call-with-stack-segment (mode thunk)
  (check-type mode (member :deep :shallow))
  (%run-handler thunk nil mode))

(sb-kernel::!dont-shake
 '(relay-exit %block-depth resumption-stack-tokens cleanup-barrier deffect handle handle-shallow perform resume-with resume
   discontinue discontinue-with cancel parked-resumption-count
   resumption resumption-p resumption-owner resumption-operation
   resumption-state list-resumptions
   unsafe-resumption-escape
   effect-operation effect-arguments unhandled-effect effect-barrier
   wrong-resumption-thread wrong-resumption-mode consumed-resumption
   sb-thread::call-with-stack-segment sb-thread::*stack-segment-mode*)
 :test)
