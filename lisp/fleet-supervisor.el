;;; fleet-supervisor.el --- Owner lease, event routing, message lane, wakes -*- lexical-binding: t; -*-

;;; Commentary:

;; The single supervisor of a data root.  Owns:
;;  - the kernel-held lease (a tiny Python helper holds flock; its death
;;    fences every later admission) and the owner descriptor;
;;  - normalized adapter events -> durable runtime observations and
;;    actionable events with receipts;
;;  - the per-runtime message lane (one in-flight prompt per chat; human
;;    messages before automatic wakes; never a blind resend);
;;  - zero-token supervision: one wake message per claimed receipt batch,
;;    dispatched only when the §9.2 admission rule holds; one bounded
;;    reminder per batch, then hold for a human.
;;
;; Nothing here polls a model.  Timers only expire declared waits, start
;; due condition-wait probes (both owned by fleet-core), and re-kick fleets
;; held by the wake cap.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'fleet-paths)
(require 'fleet-store)
(require 'fleet-eca)
(require 'fleet-core)

;;;; State

(defvar fleet-supervisor--store nil "Open store, or nil.")
(defvar fleet-supervisor--lease nil "Lease helper process while we own the root.")
(defvar fleet-supervisor--descriptor nil "Published owner descriptor plist.")
(defvar fleet-supervisor--fenced nil "Non-nil once the lease was lost or released.")
(defvar fleet-supervisor--read-only nil "Non-nil when another Emacs owns the root.")
(defvar fleet-supervisor--wait-timer nil)
(defvar fleet-supervisor--kick-timers (make-hash-table :test 'equal) "fleet-id -> coalescing timer.")
(defvar fleet-supervisor--wake-incident (make-hash-table :test 'equal) "fleet-id -> reason blocking auto wake retry.")
(defvar fleet-supervisor--wake-capped (make-hash-table :test 'equal)
  "fleet-id -> float time its supervisor's wake cap next admits a wake.
Set when admission returns `wake-rate-capped', cleared on any other outcome.
The tick re-kicks these fleets; the dashboard shows the time.")
(defvar fleet-supervisor-change-hook nil "Run after committed state changes; the dashboard subscribes.")

(defconst fleet-supervisor-wait-tick-sec 30
  "Interval of the supervisor tick: wait expiry, due probes, wake-cap re-kicks.")
(defconst fleet-supervisor-wake-batch-limit 25 "Receipts claimed per wake message.")

(defcustom fleet-supervisor-wake-cap-per-hour 12
  "Most automatic wakes one supervisor runtime gets per rolling hour.
A backstop against a runaway wake loop, not a rate to tune for: every
wake costs the commander or lieutenant a model turn.  When the runtime
already received this many `wake'/`reminder' messages in the last
`fleet-supervisor-wake-cap-window-sec' seconds, admission returns
`wake-rate-capped'.  Receipts stay pending, nothing is dropped, and the
supervisor tick re-kicks the fleet so the next admitted wake claims them as
one batch (at most `fleet-supervisor-wake-batch-limit').  Human and
commander messages are lane messages, not wakes, and are never capped.
nil or 0 disables the cap.  History (design report wake-cost §3.4): median
4 wakes per busy supervisor-hour, p90 11, max 24."
  :type '(choice (const :tag "No cap" nil) integer) :group 'fleet)

(defconst fleet-supervisor-wake-cap-window-sec 3600
  "Rolling window of `fleet-supervisor-wake-cap-per-hour', in seconds.")
(defconst fleet-supervisor-empty-turn-retries 1
  "How many times a message whose turn produced nothing is resent as is.
An empty turn (accepted, then idle with no text, no tool call and no
error) had no side effects, so one resend is safe; after that the owner's
model fallback gets its one try (`fleet-supervisor-model-fallbacks'), then
the message finishes and the failure is surfaced instead.")

(defcustom fleet-context-nudge-enabled t
  "Non-nil: remind a runtime once when a state-changing turn left its handoff stale.
After a turn with at least one successful mutating Fleet tool call
\(`fleet-supervisor-context-mutations'), Fleet compares the modification
time of the supervisor's `commander/context.md' or the operator's
`progress.md' with the turn's start; when the file was not written during
the turn it records a non-actionable `context-stale' event and queues one
`system' message naming the operations and the file.  The turn answering
that message is never checked.  nil turns the reminder off; the
re-orientation after a compaction is unaffected."
  :type 'boolean :group 'fleet)

(defconst fleet-supervisor-context-mutations
  '(("commander" . ("fleet_task_create" "fleet_task_start" "fleet_task_retask" "fleet_task_delivery"
                    "fleet_task_teardown" "fleet_delegate" "fleet_report" "fleet_decision_resolve"
                    "fleet_message_send" "fleet_artifact_verify" "fleet_external_job_settle"
                    "fleet_lieutenant_replace"))
    ("operator" . ("fleet_status" "fleet_wait" "fleet_external_job" "fleet_artifact_register")))
  "Fleet tool calls that change state the runtime's handoff file must reflect.
Keyed by stored runtime role: `commander' covers roots and lieutenants.
Reads and `fleet_events_ack' are absent: an acknowledgment alone changes
no state a successor would need.")

(defconst fleet-supervisor-compaction-drop 0.5
  "Fraction by which `session-tokens' must fall between consecutive turns.
A drop of more than this between two `turn-finished' usages of one
runtime is taken as an ECA compaction and answered by one re-orientation.")

(defconst fleet-supervisor-model-fallbacks 1
  "How many times a barren turn's message is resent on the policy fallback.
A barren turn (no text, no tool call; an error is allowed) had no side
effects.  When the owner's policy names a fallback for the runtime's
current model, the runtime moves to it and the same message is resent
once; a fallback that is itself barren finishes the message.")

(defun fleet-supervisor-store ()
  "The open store, or signal `not-started'."
  (or fleet-supervisor--store (fleet-fail 'not-started "Fleet is not started in this Emacs (M-x fleet-dashboard first)")))

(defun fleet-supervisor-owner-p () "Non-nil while this Emacs holds a live lease." (and fleet-supervisor--lease (process-live-p fleet-supervisor--lease) (not fleet-supervisor--fenced)))
(defun fleet-supervisor-read-only-p () "Non-nil in second-Emacs read-only mode." fleet-supervisor--read-only)

(defun fleet-supervisor--changed (&optional fleet-id)
  "Notify subscribers that state changed (FLEET-ID optional)."
  (run-hook-with-args 'fleet-supervisor-change-hook fleet-id))

;;;; Lease (design §6.4)

(defun fleet-supervisor--proc-start-ticks (pid)
  "Kernel process start time (clock ticks since boot) of PID, or nil."
  (when-let* ((stat (fleet-paths-read-file (format "/proc/%d/stat" pid))))
    ;; The command field may contain spaces/parens; fields after the last ')' are stable.
    (let* ((after (substring stat (1+ (cl-position ?\) stat :from-end t))))
           (fields (split-string after " " t)))
      ;; after ')' the fields start at index 3 (state), so starttime (22) is index 19
      (nth 19 fields))))

(defun fleet-supervisor--previous-owner-alive-p (desc)
  "Non-nil when descriptor DESC names a live, unreleased Emacs on this boot."
  (and desc
       (not (eq (plist-get desc :released) t))
       (equal (plist-get desc :bootId) (fleet-paths-boot-id))
       (let ((pid (plist-get desc :emacsPid)))
         (and (integerp pid) (/= pid (emacs-pid))
              (file-exists-p (format "/proc/%d" pid))
              (equal (fleet-supervisor--proc-start-ticks pid) (plist-get desc :emacsStartTicks))))))

(defun fleet-supervisor-acquire (callback)
  "Try to acquire ownership of the data root.
CALLBACK gets (:owner t) or (:owner nil :reason ...).
Runs the lease helper; never unlinks or renames the lock file."
  (let* ((lock (fleet-paths-owner-lock))
         (desc-file (fleet-paths-owner-descriptor))
         (prev (ignore-errors (fleet-store-unjson (fleet-paths-read-file desc-file))))
         (buf (generate-new-buffer " *fleet-lease*" t))
         (done nil))
    (fleet-paths-ensure-dir (fleet-paths-data-root))
    (unless (file-exists-p lock) (fleet-paths-write-atomically lock ""))
    (cond
     ((fleet-supervisor--previous-owner-alive-p prev)
      (kill-buffer buf)
      (funcall callback (list :owner nil :reason 'owner-alive :descriptor prev)))
     (t
      (let ((proc (make-process :name "fleet-lease" :buffer buf :noquery t :connection-type 'pipe
                                :command (list fleet-python-executable (fleet-paths-bridge-executable) "lease" lock)
                                :filter (lambda (p out)
                                          (with-current-buffer (process-buffer p) (insert out))
                                          (unless done
                                            (cond
                                             ((string-match-p "^acquired" out)
                                              (setq done t)
                                              (fleet-supervisor--publish-descriptor p)
                                              (funcall callback (list :owner t)))
                                             ((string-match-p "^busy" out)
                                              (setq done t)
                                              (funcall callback (list :owner nil :reason 'busy :descriptor prev))))))
                                :sentinel (lambda (p _e)
                                            (unless (process-live-p p)
                                              (if (not done)
                                                  (progn (setq done t)
                                                         (funcall callback (list :owner nil :reason 'helper-exited
                                                                                 :output (with-current-buffer buf (buffer-string)))))
                                                (when (eq p fleet-supervisor--lease)
                                                  (fleet-supervisor--fence "lease helper exited"))))))))
        proc)))))

(defun fleet-supervisor--publish-descriptor (proc)
  "Record PROC as the lease holder and publish owner.json under the lock."
  (let ((desc (list :ownerId (fleet-paths-uuid) :epoch (fleet-paths-uuid) :bootId (fleet-paths-boot-id)
                    :emacsPid (emacs-pid) :emacsStartTicks (fleet-supervisor--proc-start-ticks (emacs-pid))
                    :socket (ignore-errors (fleet-paths-socket)) :acquiredAt (fleet-paths-now) :released :false)))
    (setq fleet-supervisor--lease proc
          fleet-supervisor--descriptor desc
          fleet-supervisor--fenced nil
          fleet-core-owner (list :epoch (plist-get desc :epoch)
                                 :live-p (lambda () (fleet-supervisor-owner-p))))
    (fleet-paths-write-atomically (fleet-paths-owner-descriptor) (fleet-store-json desc) #o600)))

(defun fleet-supervisor--fence (reason)
  "Fence all further admissions because of REASON."
  (setq fleet-supervisor--fenced t)
  (message "Fleet: ownership fenced (%s); no further launches or mutations from this Emacs" reason)
  (fleet-supervisor--changed))

(defun fleet-supervisor-release ()
  "Normal release: refuse while owned runtimes live.
Otherwise mark released and drop the lease."
  (when (fleet-supervisor-owner-p)
    (let ((live (fleet-store-scalar (fleet-supervisor-store) "SELECT COUNT(*) FROM runtimes WHERE lifecycle NOT IN ('stopped','never-launched')")))
      (when (> live 0)
        (fleet-fail 'runtimes-live "Stop all runtimes (park, then fleet-commander-stop) before releasing ownership" :live live)))
    (setq fleet-supervisor--fenced t)
    (when fleet-supervisor--descriptor
      (fleet-paths-write-atomically (fleet-paths-owner-descriptor)
                                    (fleet-store-json (plist-put (copy-sequence fleet-supervisor--descriptor) :released t)) #o600))
    (delete-process fleet-supervisor--lease)
    (setq fleet-supervisor--lease nil)
    t))

;;;; Start / stop

(defun fleet-supervisor-start (callback)
  "Open the store as owner (or read-only), install sinks, reconcile.
CALLBACK gets a mode plist."
  (if fleet-supervisor--store
      (funcall callback (list :mode (if fleet-supervisor--read-only 'read-only 'owner)))
    (fleet-supervisor-acquire
     (lambda (r)
       (condition-case err
           (if (plist-get r :owner)
               (progn
                 (setq fleet-supervisor--store (fleet-store-open (fleet-paths-db-file))
                       fleet-supervisor--read-only nil
                       fleet-core-event-sink #'fleet-supervisor-handle-event
                       fleet-core-operator-message-sink #'fleet-supervisor--on-operator-message
                       fleet-eca-human-sink #'fleet-supervisor--human-sink)
                 (add-hook 'fleet-store-actionable-event-hook #'fleet-supervisor--on-actionable-event)
                 (fleet-supervisor--start-timers)
                 (fleet-core-reconcile-runtimes
                  fleet-supervisor--store
                  (lambda (summary)
                    (fleet-supervisor--changed)
                    (funcall callback (list :mode 'owner :reconciled summary)))))
             (setq fleet-supervisor--store (fleet-store-open (fleet-paths-db-file) t)
                   fleet-supervisor--read-only t)
             (funcall callback (list :mode 'read-only :reason (plist-get r :reason) :descriptor (plist-get r :descriptor))))
         (fleet-error (funcall callback (list :mode 'error :error (fleet-error-string err))))
         (error (funcall callback (list :mode 'error :error (error-message-string err)))))))))

(defun fleet-supervisor--start-timers ()
  "Start the declared-wait deadline timer."
  (unless fleet-supervisor--wait-timer
    (setq fleet-supervisor--wait-timer
          (run-with-timer fleet-supervisor-wait-tick-sec fleet-supervisor-wait-tick-sec #'fleet-supervisor--tick))))

(defun fleet-supervisor--tick ()
  "Periodic: expire declared waits, start due condition-wait probes, rekick.
Expiry runs first so a wait past its horizon is closed once and never
probed again.  Core owns both facts and hands them to the operator (or, if
it cannot be reached, to the supervisor as an actionable event); this only
ticks and kicks.  Never sends a wake by itself.  Also re-kicks fleets held
by the wake cap once their window admits a wake again (see
`fleet-supervisor--rekick-capped').  Each step has its own error guard so
one failing step does not skip the others."
  (when (and fleet-supervisor--store (fleet-supervisor-owner-p))
    (condition-case err
        (when (> (fleet-core-expire-waits fleet-supervisor--store) 0)
          (dolist (f (fleet-store-fleets fleet-supervisor--store)) (fleet-supervisor-kick (plist-get f :id) 'event)))
      (error (message "fleet-supervisor: tick error: %s" (error-message-string err))))
    (condition-case err
        (fleet-core-run-due-probes fleet-supervisor--store)
      (error (message "fleet-supervisor: probe tick error: %s" (error-message-string err))))
    (condition-case err
        (fleet-supervisor--rekick-capped fleet-supervisor--store)
      (error (message "fleet-supervisor: wake-cap rekick error: %s" (error-message-string err))))))

(defun fleet-supervisor--on-operator-message (runtime-id)
  "Dispatch RUNTIME-ID's lane soon: core queued a `system' message for it.
Installed as `fleet-core-operator-message-sink'.  A zero timer keeps the
dispatch out of the caller's transaction and process filter."
  (let ((store fleet-supervisor--store))
    (when store
      (run-with-timer 0 nil (lambda ()
                              (condition-case err
                                  (when (eq store fleet-supervisor--store)
                                    (fleet-supervisor--dispatch-lane store runtime-id))
                                (error (message "fleet-supervisor: system message dispatch failed: %s" (error-message-string err)))))))))

(defun fleet-supervisor--rekick-capped (store)
  "Kick every fleet held by the wake cap whose cap now admits a wake.
The time is recomputed from STORE rather than trusted from the table, so a
changed `fleet-supervisor-wake-cap-per-hour' or a replaced commander takes
effect at the next tick.  The kick is the ordinary coalesced admission; any
other blocker then applies and clears the entry."
  (let ((now (float-time)) (due nil))
    (maphash (lambda (fid _until)
               (let* ((rid (plist-get (fleet-store-get store "fleets" fid) :commander-runtime-id))
                      (until (fleet-supervisor-wake-cap-until store rid now)))
                 (if (or (null until) (<= until now))
                     (push fid due)
                   (puthash fid until fleet-supervisor--wake-capped))))
             fleet-supervisor--wake-capped)
    (dolist (fid due)
      (remhash fid fleet-supervisor--wake-capped)
      (fleet-supervisor-kick fid 'wake-cap))))

(defun fleet-supervisor--on-actionable-event (fleet-id _event-id _kind)
  "Schedule a wake admission for FLEET-ID after an actionable event.
Installed on `fleet-store-actionable-event-hook' so that actionable events
raised by RPC tool calls (task done/failed/blocked, decisions) and by the
operations journal are delivered without waiting for an unrelated kick."
  (fleet-supervisor-kick fleet-id 'event))

(defun fleet-supervisor-stop ()
  "Close the store and timers in this Emacs without stopping any runtime."
  (remove-hook 'fleet-store-actionable-event-hook #'fleet-supervisor--on-actionable-event)
  (when fleet-supervisor--wait-timer (cancel-timer fleet-supervisor--wait-timer) (setq fleet-supervisor--wait-timer nil))
  (maphash (lambda (_k tm) (cancel-timer tm)) fleet-supervisor--kick-timers)
  (clrhash fleet-supervisor--kick-timers)
  (clrhash fleet-supervisor--wake-capped)
  (when fleet-supervisor--store (fleet-store-close fleet-supervisor--store))
  (setq fleet-supervisor--store nil fleet-core-event-sink nil fleet-core-operator-message-sink nil fleet-eca-human-sink nil))

;;;; Runtime observations from adapter events

(defun fleet-supervisor-handle-event (ev)
  "Sink for normalized adapter events EV.
Records observations, routes lane and wakes."
  (let* ((store fleet-supervisor--store)
         (rid (plist-get ev :runtime-id))
         (rt (and store rid (fleet-store-get store "runtimes" rid))))
    (when (and rt (equal (plist-get rt :owner-epoch) (plist-get ev :owner-epoch)))
      (condition-case err
          (fleet-supervisor--handle store rt ev)
        (error (message "fleet-supervisor: event %s failed: %s" (plist-get ev :kind) (error-message-string err))))
      (fleet-supervisor--changed (plist-get rt :fleet-id)))))

(defun fleet-supervisor--seconds-between (from to)
  "Float seconds between ISO timestamps FROM and TO, or nil."
  (fleet-paths-seconds-between from to))

(defun fleet-supervisor--approval-cleared (rt tool-id)
  "Observation plist removing TOOL-ID from RT's stored pending approvals.
A tool that starts running, finishes, or is answered by Fleet is no longer
waiting for approval, whichever side (human, trust mode, Fleet) resolved it.
Returns nil when nothing changes so callers can append it unconditionally."
  (let* ((raw (plist-get rt :pending-approvals))
         (current (and raw (append (fleet-store-unjson raw) nil))))
    (when (and current tool-id (member tool-id current))
      (let ((rest (delete tool-id current)))
        (list :pending-approvals (and rest (fleet-store-json (vconcat rest))))))))

(defun fleet-supervisor--observe (store rid plist)
  "Record observation PLIST on runtime RID."
  (fleet-store-transaction store
    (fleet-store-exec store "UPDATE runtimes SET observation_revision = observation_revision + 1 WHERE id = ?" rid)
    (fleet-store-update store "runtimes" rid (fleet-store-touch (append (list :last-activity-at (fleet-paths-now)) plist)))))

(defun fleet-supervisor--eca-refusal-p (name output)
  "Non-nil when a failed call NAME with OUTPUT was refused by ECA, not by Fleet.
ECA validates arguments against the MCP inputSchema and answers a call
missing a required parameter itself; it never reaches the socket (see
docs/eca-compatibility.md).  Fleet's own refusals travel back as a JSON
object with an `error' key, so the two are told apart by the text."
  (and (stringp name) (string-prefix-p "fleet_" name)
       (stringp output)
       (or (string-match-p "missing required params" output)
           (string-prefix-p "INVALID_ARGS" output))))

(defun fleet-supervisor--record-eca-refusal (store rt ev)
  "Append a `tool-call' event for a Fleet tool call ECA refused before forwarding.
Live run 2026-09-17: a commander dropped `name', `kind' and the idempotency
key from a fleet_task_create; ECA refused it and the store never saw the
call, so the transcript showed one error more than telemetry counted.  The
RPC layer records every call it receives; this records the ones it cannot."
  (when (and (plist-get ev :error)
             (fleet-supervisor--eca-refusal-p (plist-get ev :name) (plist-get ev :output)))
    (fleet-store-transaction store
      (fleet-store-append-event store :fleet-id (plist-get rt :fleet-id) :task-id (plist-get rt :task-id) :runtime-id (plist-get rt :id)
                                :kind "tool-call" :source "eca"
                                :payload (list :operation (plist-get ev :name) :role (fleet-core-effective-role store rt)
                                               :outcome "refused" :code "eca-invalid-args"
                                               :ms (or (plist-get ev :ms) 0) :phase nil
                                               :output (plist-get ev :output))))))

(defun fleet-supervisor--handle (store rt ev)
  "Dispatch EV for runtime RT."
  (let ((rid (plist-get rt :id)) (fid (plist-get rt :fleet-id)) (tid (plist-get rt :task-id)) (kind (plist-get ev :kind)))
    (pcase kind
      ('turn-started (fleet-supervisor--observe store rid (list :turn-state "running"))
                     (fleet-supervisor--message-transition store (plist-get ev :message-id) "turn-observed" nil))
      ('prompt-accepted (fleet-supervisor--message-transition store (plist-get ev :message-id) "accepted" (list :model (plist-get ev :model))))
      ('turn-stopping (fleet-supervisor--observe store rid (list :turn-state "stopping")))
      ('turn-idle-observed
       (fleet-supervisor--observe store rid (list :turn-state "idle" :active-tool nil))
       (let* ((mid (plist-get ev :message-id))
              (m (and mid (fleet-store-get store "messages" mid)))
              (empty (and m (plist-get ev :empty) t))
              (barren (and m (plist-get ev :barren) t))
              (retry (and empty (fleet-supervisor--empty-turn-retry-p store m)))
              (fallback (and barren (not retry) (fleet-supervisor--model-fallback-for store rt m)))
              ;; Read before this turn's own `turn-finished' is appended.
              (prev-tokens (fleet-supervisor--last-session-tokens store rt)))
         ;; Telemetry: one non-actionable event per finished turn with usage and duration.
         (fleet-store-transaction store
           (fleet-store-append-event store :fleet-id fid :task-id tid :runtime-id rid :kind "turn-finished" :source "eca"
                                     :payload (list :message-id mid :origin (and m (plist-get m :origin))
                                                    :stopped (plist-get ev :was-stopping) :error (and (plist-get ev :error-text) t)
                                                    :empty empty :barren barren :model (plist-get rt :model) :usage (plist-get ev :usage)
                                                    :seconds (fleet-supervisor--seconds-between (plist-get ev :submitted-at) (plist-get ev :at)))))
         (cond
          (retry (fleet-supervisor--retry-empty-turn store rt m))
          (fallback (fleet-supervisor--fall-back-model store rt m fallback (plist-get ev :error-text)))
          (t
           (when mid
             (fleet-supervisor--message-transition store mid "finished"
                                                   (list :source (plist-get ev :source) :error-text (plist-get ev :error-text)
                                                         :usage (plist-get ev :usage) :empty empty :barren barren)))
           (when barren (fleet-supervisor--give-up-barren-turn store rt m (plist-get ev :error-text)))
           (when mid (fleet-supervisor--on-message-finished store rt mid barren))
           (when (and m (not barren)) (fleet-supervisor--check-context-updated store rt m ev))))
         (fleet-supervisor--check-compaction store rt m prev-tokens (plist-get ev :usage)))
       ;; Dispatch the next queued message only after the current input chunk
       ;; is fully observed: ECA emits `statusChanged idle' and `progress
       ;; finished' together, and a prompt submitted from inside the first
       ;; would receive the second as its own terminal (openclaw, 2026-09-10).
       (run-with-timer 0 nil #'fleet-supervisor--dispatch-lane store rid)
       (when (equal (plist-get rt :role) "commander") (fleet-supervisor-kick fid 'turn-end)))
      ((or 'tool-running 'tool-preparing)
       (fleet-supervisor--observe store rid (append (list :active-tool (fleet-store-json (list :id (plist-get ev :tool-id) :name (plist-get ev :name) :since (plist-get ev :at))))
                                                    (fleet-supervisor--approval-cleared rt (plist-get ev :tool-id)))))
      ('tool-finished
       (fleet-supervisor--observe store rid (append (list :active-tool nil)
                                                    (fleet-supervisor--approval-cleared rt (plist-get ev :tool-id))))
       (fleet-supervisor--record-eca-refusal store rt ev))
      ((or 'tool-approved-by-fleet 'tool-rejected-by-fleet)
       (fleet-supervisor--observe store rid (fleet-supervisor--approval-cleared rt (plist-get ev :tool-id))))
      ('tool-approval-required
       (fleet-supervisor--observe store rid (list :pending-approvals (fleet-store-json (vconcat (cl-adjoin (plist-get ev :tool-id)
                                                                                                              (let ((raw (plist-get rt :pending-approvals)))
                                                                                                                (and raw (append (fleet-store-unjson raw) nil)))
                                                                                                              :test #'equal)))))
       ;; Not actionable: only a human can approve a native tool call (in the
       ;; chat, or by trust mode).  Waking the commander for it produced paid
       ;; turns and fabricated "approved" dispositions in rehearsal 1.  The
       ;; dashboard surfaces it as attention instead.
       (fleet-store-transaction store
         (fleet-store-append-event store :fleet-id fid :task-id tid :runtime-id rid :kind "tool-approval-required"
                                   :payload (list :tool-id (plist-get ev :tool-id) :name (plist-get ev :name) :summary (plist-get ev :summary)))))
      ('tool-rejected (fleet-supervisor--observe store rid (fleet-supervisor--approval-cleared rt (plist-get ev :tool-id))))
      ('question-opened
       (fleet-supervisor--observe store rid (list :pending-question (fleet-store-json (list :request-id (plist-get ev :request-id) :question (plist-get ev :question)
                                                                                         :options (vconcat (plist-get ev :options)) :at (plist-get ev :at)))))
       (fleet-store-transaction store
         (fleet-store-append-event store :fleet-id fid :task-id tid :runtime-id rid :kind "question-opened"
                                   :payload (list :question (plist-get ev :question) :options (vconcat (plist-get ev :options)) :request-id (plist-get ev :request-id))
                                   :actionable (equal (plist-get rt :role) "operator")))
       (fleet-supervisor-kick fid 'event))
      ('question-answered (fleet-supervisor--observe store rid (list :pending-question nil)))
      ;; The model catalog is the same for every runtime of this ECA install;
      ;; keep the latest durably so fleet-new and the commander can offer it.
      ('catalog-updated
       (fleet-store-record-eca-catalog store :models (plist-get ev :models) :variants (plist-get ev :variants)
                                       :default-model (plist-get ev :default-model)))
      ('delivery-unknown
       (fleet-supervisor--observe store rid (list :turn-state "unknown"))
       (fleet-supervisor--message-transition store (plist-get ev :message-id) "delivery-unknown" nil)
       (fleet-supervisor--freeze-batch-for store (plist-get ev :message-id) "held-unknown" "needs-reconciliation")
       (fleet-store-transaction store
         (fleet-store-append-event store :fleet-id fid :task-id tid :runtime-id rid :kind "delivery-unknown"
                                   :payload (list :message-id (plist-get ev :message-id)) :actionable (equal (plist-get rt :role) "operator"))))
      ('prompt-rejected
       (fleet-supervisor--message-transition store (plist-get ev :message-id) "rejected" (list :error (plist-get ev :error) :status (plist-get ev :status)))
       (fleet-supervisor--release-batch-for store (plist-get ev :message-id))
       (puthash fid (format "wake rejected: %s" (or (plist-get ev :error) (plist-get ev :status))) fleet-supervisor--wake-incident))
      ('connection-lost
       (unless (member (plist-get rt :lifecycle) '("stopping" "stopped" "stop-unknown"))
         (fleet-supervisor--observe store rid (list :connection-state "lost" :turn-state nil))
         (when-let* ((mid (plist-get ev :in-flight-message)))
           (fleet-supervisor--message-transition store mid "delivery-unknown" (list :reason "connection lost mid-turn"))
           (fleet-supervisor--freeze-batch-for store mid "held-unknown" "needs-reconciliation"))
         (fleet-store-transaction store
           (fleet-store-update store "runtimes" rid (fleet-store-touch (list :lifecycle "lost")))
           (when tid
             (fleet-store-update store "tasks" tid (fleet-store-touch (list :detail "runtime connection lost; service not yet proven stopped" :detail-at (fleet-paths-now)))))
           (fleet-store-append-event store :fleet-id fid :task-id tid :runtime-id rid :kind "runtime-lost"
                                     :payload (list :exit-status (plist-get ev :exit-status)) :actionable t))
         (fleet-supervisor-kick fid 'event)))
      ('protocol-error
       (fleet-store-transaction store
         (fleet-store-append-event store :fleet-id fid :task-id tid :runtime-id rid :kind "protocol-error" :payload (list :error (plist-get ev :error)) :actionable t)))
      (_ nil))))

;;;; Message lane

(defun fleet-supervisor--message-transition (store mid state evidence)
  "Move message MID to STATE with EVIDENCE when it exists."
  (when (and mid (fleet-store-get store "messages" mid))
    (fleet-store-transaction store
      (fleet-store-update store "messages" mid (fleet-store-touch (list :state state :evidence (and evidence (fleet-store-json evidence))))))))

(cl-defun fleet-supervisor-enqueue (store &key fleet-id task-id target-runtime-id origin text sender idempotency-key brief-revision no-dispatch)
  "Durably queue TEXT for TARGET-RUNTIME-ID.
NO-DISPATCH leaves the message for the caller's own lane dispatch (the
turn-end handler dispatches from a zero timer, never from inside itself).
Return (:message-id ID :state STATE :replayed BOOL)."
  (when (and idempotency-key (fleet-store-query1 store "SELECT id, state FROM messages WHERE sender = ? AND idempotency_key = ?" sender idempotency-key))
    (let ((m (fleet-store-query1 store "SELECT id, state FROM messages WHERE sender = ? AND idempotency_key = ?" sender idempotency-key)))
      (cl-return-from fleet-supervisor-enqueue (list :message-id (plist-get m :id) :state (plist-get m :state) :replayed t))))
  (let* ((fleet (fleet-store-get store "fleets" fleet-id))
         (rt (fleet-store-get store "runtimes" target-runtime-id))
         (id (fleet-paths-uuid)) (now (fleet-paths-now))
         (state (if (and (equal (plist-get rt :role) "operator") (member (plist-get fleet :lifecycle) '("parking" "parked"))) "held" "queued")))
    (unless rt (fleet-fail 'no-such-runtime "Unknown target runtime" :runtime-id target-runtime-id))
    (fleet-store-transaction store
      (fleet-store-insert store "messages"
                          (list :id id :idempotency-key idempotency-key :sender sender :fleet-id fleet-id :task-id task-id
                                :target-runtime-id target-runtime-id :origin origin :text text :state state
                                :brief-revision brief-revision :created-at now :updated-at now)))
    (unless no-dispatch (fleet-supervisor--dispatch-lane store target-runtime-id))
    (let ((m (fleet-store-get store "messages" id)))
      (list :message-id id :state (plist-get m :state) :replayed nil))))

;;;; Context persistence (design note 26)

(defconst fleet-supervisor--context-nudge-key "context-nudge:"
  "Idempotency-key prefix of the reminder after a stale handoff.")
(defconst fleet-supervisor--context-reorient-key "context-reorient:"
  "Idempotency-key prefix of the re-orientation after a compaction.")

(defun fleet-supervisor-context-message-p (m &optional kind)
  "Non-nil when message M is Fleet's own context message.
KIND `nudge' or `reorient' narrows it to one of the two.  Both are
`system' messages from sender \"fleet\" told apart by their idempotency key,
since the origin set is fixed by the schema."
  (let ((key (plist-get m :idempotency-key)))
    (and (equal (plist-get m :origin) "system") (equal (plist-get m :sender) "fleet") (stringp key)
         (cl-some (lambda (prefix) (string-prefix-p prefix key))
                  (pcase kind
                    ('nudge (list fleet-supervisor--context-nudge-key))
                    ('reorient (list fleet-supervisor--context-reorient-key))
                    (_ (list fleet-supervisor--context-nudge-key fleet-supervisor--context-reorient-key)))))))

(defun fleet-supervisor--context-file (store rt)
  "Handoff file runtime RT must keep current, or nil.
A supervisor's `commander/context.md' in its fleet's artifact root; an
operator's `progress.md' in its task directory."
  (if (equal (plist-get rt :role) "operator")
      (when-let* ((task (and (plist-get rt :task-id) (fleet-store-get store "tasks" (plist-get rt :task-id)))))
        (expand-file-name "progress.md" (fleet-core-task-dir store task)))
    (when-let* ((root (plist-get (fleet-store-get store "fleets" (plist-get rt :fleet-id)) :artifact-root)))
      (expand-file-name "commander/context.md" root))))

(defun fleet-supervisor--turn-mutations (store rt since)
  "Distinct mutating Fleet operations RT called successfully at or after SINCE.
Read from the `tool-call' events the RPC layer records for every call."
  (let ((ops (cdr (assoc (plist-get rt :role) fleet-supervisor-context-mutations)))
        (found nil))
    (dolist (row (fleet-store-query store "SELECT payload FROM events WHERE fleet_id = ? AND runtime_id = ? AND kind = 'tool-call' AND created_at >= ? ORDER BY seq"
                                    (plist-get rt :fleet-id) (plist-get rt :id) since))
      (let* ((p (fleet-store-unjson (plist-get row :payload))) (op (plist-get p :operation)))
        (when (and (equal (plist-get p :outcome) "ok") (member op ops))
          (cl-pushnew op found :test #'equal))))
    (nreverse found)))

(defun fleet-supervisor--check-context-updated (store rt m ev)
  "Nudge RT once when its turn on message M changed state but not its handoff.
EV is the turn-idle observation; its `:submitted-at' is the turn's start.
The turn answering a nudge is not checked, so a nudge never begets one."
  (when-let* ((fleet-context-nudge-enabled)
              ((not (fleet-supervisor-context-message-p m 'nudge)))
              (start (or (plist-get ev :submitted-at) (plist-get m :created-at)))
              (start-time (fleet-paths-time-float start))
              (file (fleet-supervisor--context-file store rt))
              (ops (fleet-supervisor--turn-mutations store rt start)))
    (let ((mtime (and (file-exists-p file) (float-time (file-attribute-modification-time (file-attributes file))))))
      (when (or (null mtime) (< mtime start-time))
        (let ((name (if (equal (plist-get rt :role) "operator") "progress.md" "commander/context.md")))
          (fleet-store-transaction store
            (fleet-store-append-event store :fleet-id (plist-get rt :fleet-id) :task-id (plist-get rt :task-id) :runtime-id (plist-get rt :id)
                                      :kind "context-stale" :source "fleet"
                                      :payload (list :message-id (plist-get m :id) :file file :operations (vconcat ops)
                                                     :turn-started-at start :mtime (and mtime (format-time-string "%Y-%m-%dT%H:%M:%S.%3NZ" mtime t)))))
          (fleet-supervisor--queue-context-message
           store rt (concat fleet-supervisor--context-nudge-key (plist-get m :id))
           (format "Fleet context check: your last turn changed fleet state (%s) but `%s` was not updated (%s). Make a small edit so it matches what you just did, then end your turn. This reminder is sent once and this turn is not checked."
                   (string-join ops ", ") name file)))))))

(defun fleet-supervisor--usage-tokens (usage)
  "Numeric `:session-tokens' of USAGE, or nil."
  (let ((v (plist-get usage :session-tokens)))
    (cond ((numberp v) v)
          ((and (stringp v) (string-match-p "\\`[0-9.]+\\'" v)) (string-to-number v)))))

(defun fleet-supervisor--last-session-tokens (store rt)
  "`session-tokens' of RT's latest `turn-finished' that reported usage, or nil."
  (cl-some (lambda (row) (fleet-supervisor--usage-tokens (plist-get (fleet-store-unjson (plist-get row :payload)) :usage)))
           (fleet-store-query store "SELECT payload FROM events WHERE fleet_id = ? AND runtime_id = ? AND kind = 'turn-finished' ORDER BY seq DESC LIMIT 20"
                              (plist-get rt :fleet-id) (plist-get rt :id))))

(defun fleet-supervisor--check-compaction (store rt m prev-tokens usage)
  "Re-orient RT once when its context fell as ECA compaction leaves it.
PREV-TOKENS is the previous turn's `session-tokens', USAGE this turn's
\(message M's turn, M may be nil).  A fall of more than
`fleet-supervisor-compaction-drop' queues one `system' message carrying the
role doctrine and the current handoff (`fleet-core-reorientation-payload').
The turn on a re-orientation is not itself checked, so a re-orientation
that triggers another compaction cannot loop."
  (let ((now (fleet-supervisor--usage-tokens usage)))
    (when (and now prev-tokens (> prev-tokens 0)
               (< now (* prev-tokens (- 1 fleet-supervisor-compaction-drop)))
               (not (and m (fleet-supervisor-context-message-p m 'reorient)))
               (member (plist-get rt :lifecycle) '("ready")))
      (let ((key (concat fleet-supervisor--context-reorient-key (or (plist-get m :id) (fleet-paths-uuid)))))
        (fleet-store-transaction store
          (fleet-store-append-event store :fleet-id (plist-get rt :fleet-id) :task-id (plist-get rt :task-id) :runtime-id (plist-get rt :id)
                                    :kind "context-compacted" :source "fleet"
                                    :payload (list :message-id (plist-get m :id) :from-tokens prev-tokens :to-tokens now)))
        (fleet-supervisor--queue-context-message store rt key (fleet-core-reorientation-payload store rt))))))

(defun fleet-supervisor--queue-context-message (store rt key text)
  "Queue Fleet's `system' TEXT for runtime RT under idempotency KEY.
Not dispatched here: the turn-end handler dispatches the lane from a zero
timer once the turn is fully observed.  An operator message carries the
task's brief revision, so a retask cancels it before dispatch."
  (fleet-supervisor-enqueue store :fleet-id (plist-get rt :fleet-id) :task-id (plist-get rt :task-id)
                            :target-runtime-id (plist-get rt :id) :origin "system" :sender "fleet"
                            :idempotency-key key :text text :no-dispatch t
                            :brief-revision (when-let* ((tid (plist-get rt :task-id)))
                                              (plist-get (fleet-store-get store "tasks" tid) :brief-revision))))

;;;; Empty turns

(defun fleet-supervisor--empty-turn-attempts (store mid)
  "Number of empty turns already recorded for message MID."
  (fleet-store-scalar store "SELECT COUNT(*) FROM events WHERE kind = 'turn-empty' AND payload LIKE ?"
                      (format "%%\"message-id\":\"%s\"%%" mid)))

(defun fleet-supervisor--empty-turn-retry-p (store m)
  "Non-nil when message M may be resent after an empty turn."
  (< (fleet-supervisor--empty-turn-attempts store (plist-get m :id)) fleet-supervisor-empty-turn-retries))

(defun fleet-supervisor--retry-empty-turn (store rt m)
  "Put message M back on RT's lane after a turn that produced nothing.
The lane pump resends it from the next zero timer, ahead of anything
queued later.  Recorded as a non-actionable `turn-empty' event; the
count of those bounds the retries."
  (let* ((mid (plist-get m :id)) (attempt (1+ (fleet-supervisor--empty-turn-attempts store mid))))
    (fleet-store-transaction store
      (fleet-store-update store "messages" mid
                          (fleet-store-touch (list :state "queued"
                                                   :evidence (fleet-store-json (list :reason "empty turn" :attempt attempt)))))
      (fleet-store-append-event store :fleet-id (plist-get rt :fleet-id) :task-id (plist-get rt :task-id) :runtime-id (plist-get rt :id)
                                :kind "turn-empty" :source "eca"
                                :payload (list :message-id mid :origin (plist-get m :origin) :attempt attempt :retrying t)))
    (message "Fleet: %s turn ended with no output; resending the %s message (attempt %d)"
             (plist-get rt :role) (plist-get m :origin) (1+ attempt))))

(defun fleet-supervisor--give-up-barren-turn (store rt m error-text)
  "Record that message M's turn did nothing again and will not be resent.
`turn-empty' when the turn reported nothing, `turn-failed' when it ended
with ERROR-TEXT.  Actionable for an operator (the commander can retask or
escalate); a commander's own barren turn is surfaced to the human only,
since waking the commander about it would loop."
  (let* ((mid (plist-get m :id)) (attempt (1+ (fleet-supervisor--empty-turn-attempts store mid)))
         (operator (equal (plist-get rt :role) "operator")))
    (fleet-store-transaction store
      (fleet-store-append-event store :fleet-id (plist-get rt :fleet-id) :task-id (plist-get rt :task-id) :runtime-id (plist-get rt :id)
                                :kind (if error-text "turn-failed" "turn-empty") :source "eca" :actionable operator
                                :payload (list :message-id mid :origin (plist-get m :origin) :attempt attempt :retrying nil
                                               :model (plist-get rt :model) :error-text error-text)))
    (if error-text
        (message "Fleet: %s turn on %s failed without doing anything (%s); the %s message was not resent — retask on another model, resend it yourself, or check the ECA stderr buffer"
                 (plist-get rt :role) (plist-get rt :model) (fleet-eca--clip error-text 120) (plist-get m :origin))
      (message "Fleet: %s turn ended with no output %d times; the %s message was not resent — resend it yourself or check the ECA stderr buffer"
               (plist-get rt :role) attempt (plist-get m :origin)))))

;;;; Model fallback (owner policy, see fleet-policy.el)

(defun fleet-supervisor--model-fallback-attempts (store mid)
  "Number of model fallbacks already applied to message MID."
  (fleet-store-scalar store "SELECT COUNT(*) FROM events WHERE kind = 'model-fallback' AND payload LIKE ?"
                      (format "%%\"message-id\":\"%s\"%%" mid)))

(defun fleet-supervisor--model-fallback-for (store rt m)
  "Fallback selection for a barren turn of message M on runtime RT, or nil.
Nil when the policy is absent or unreadable, names no fallback for RT's
current model, names one ECA does not offer or the same model again, when
M already used its fallback, or when RT has no live connection to re-pin."
  (let* ((policy (condition-case nil (fleet-core-model-policy) (fleet-error nil)))
         (fb (fleet-policy-fallback policy (plist-get rt :model)))
         (known (plist-get (fleet-store-eca-catalog store) :models)))
    (and fb
         (not (equal (plist-get fb :model) (plist-get rt :model)))
         (or (null known) (member (plist-get fb :model) known))
         (< (fleet-supervisor--model-fallback-attempts store (plist-get m :id)) fleet-supervisor-model-fallbacks)
         (fleet-eca-conn (plist-get rt :id))
         fb)))

(defun fleet-supervisor--fall-back-model (store rt m fb error-text)
  "Move RT to fallback FB and put message M back on its lane.
The turn was barren (nothing to repeat), so the same message is resent
on the new model from the next zero timer.  The runtime row takes the
new effective model/variant; the task's own request is untouched, so a
later operator of the task starts on the preferred model again.
Recorded as a non-actionable `model-fallback' event; the count of those
per message bounds the fallbacks."
  (let* ((rid (plist-get rt :id)) (mid (plist-get m :id))
         (conn (fleet-eca-conn rid))
         (from (cons (plist-get rt :model) (plist-get rt :variant)))
         (pinned (fleet-eca-select-model conn (plist-get fb :model) (plist-get fb :variant))))
    (fleet-store-transaction store
      (fleet-store-update store "runtimes" rid (fleet-store-touch (list :model (car pinned) :variant (cdr pinned))))
      (fleet-store-update store "messages" mid
                          (fleet-store-touch (list :state "queued"
                                                   :evidence (fleet-store-json (list :reason "model fallback" :from-model (car from) :model (car pinned)
                                                                                     :error-text error-text)))))
      (fleet-store-append-event store :fleet-id (plist-get rt :fleet-id) :task-id (plist-get rt :task-id) :runtime-id rid
                                :kind "model-fallback" :source "eca"
                                :payload (list :message-id mid :origin (plist-get m :origin)
                                               :from-model (car from) :from-variant (cdr from)
                                               :model (car pinned) :variant (cdr pinned)
                                               :error-text error-text)))
    (fleet-supervisor--changed (plist-get rt :fleet-id))
    (message "Fleet: %s turn on %s did nothing%s; resending the %s message on %s"
             (plist-get rt :role) (car from)
             (if error-text (format " (%s)" (fleet-eca--clip error-text 120)) "")
             (plist-get m :origin) (car pinned))))

(defun fleet-supervisor--lane-busy-p (store rid conn)
  "Non-nil when RID's chat lane already has an in-flight prompt."
  (or (and conn (fleet-eca-conn-turn conn))
      (> (fleet-store-scalar store "SELECT COUNT(*) FROM messages WHERE target_runtime_id = ? AND state IN ('dispatching','accepted','turn-observed','delivery-unknown')" rid) 0)))

(defun fleet-supervisor--next-message (store rid)
  "Oldest queued message for RID, humans first."
  (fleet-store-query1 store "SELECT * FROM messages WHERE target_runtime_id = ? AND state = 'queued'
                             ORDER BY CASE origin WHEN 'human' THEN 0 WHEN 'boot' THEN 1 WHEN 'commander' THEN 2 ELSE 3 END, created_at ASC LIMIT 1" rid))

(defun fleet-supervisor--dispatch-lane (store rid)
  "Dispatch the next queued message for runtime RID.
Only when the lane is free and admission holds."
  (when (fleet-supervisor-owner-p)
    (let* ((rt (fleet-store-get store "runtimes" rid))
           (conn (fleet-eca-conn rid)))
      (when (and rt conn (eq (fleet-eca-conn-state conn) 'ready) (equal (plist-get rt :lifecycle) "ready")
                 (not (fleet-supervisor--lane-busy-p store rid conn)))
        (when-let* ((m (fleet-supervisor--next-message store rid)))
          (cond
           ;; Target must still be the current runtime and scope unchanged.
           ((not (fleet-supervisor--target-current-p store rt m))
            (fleet-supervisor--message-transition store (plist-get m :id) "cancelled-before-dispatch" (list :reason "target runtime or brief revision changed"))
            (fleet-supervisor--release-batch-for store (plist-get m :id))
            (fleet-supervisor--dispatch-lane store rid))
           ;; A pending question/approval on the target: control replies, not prompts, are needed.
           ((or (fleet-eca-conn-pending-question conn) (fleet-eca-conn-pending-approvals conn)) nil)
           (t
            (fleet-supervisor--message-transition store (plist-get m :id) "dispatching" nil)
            (fleet-eca-submit conn :message-id (plist-get m :id) :text (plist-get m :text)
                              :callback (lambda (r) (fleet-supervisor--on-submit-outcome store rid m r))))))))))

(defun fleet-supervisor--target-current-p (store rt m)
  "Non-nil when message M may still be sent to runtime RT."
  (and (equal (plist-get rt :lifecycle) "ready")
       (if (equal (plist-get rt :role) "operator")
           (let ((task (fleet-store-get store "tasks" (plist-get rt :task-id))))
             (and (equal (plist-get task :current-runtime-id) (plist-get rt :id))
                  (or (null (plist-get m :brief-revision)) (eql (plist-get m :brief-revision) (plist-get task :brief-revision)))))
         (equal (plist-get (fleet-store-get store "fleets" (plist-get rt :fleet-id)) :commander-runtime-id) (plist-get rt :id)))))

(defun fleet-supervisor--on-submit-outcome (store rid m r)
  "Record submission outcome R for message M on runtime RID."
  (let ((mid (plist-get m :id)))
    (pcase (plist-get r :outcome)
      ('accepted (fleet-supervisor--message-transition store mid "accepted" (plist-get r :evidence))
                 (fleet-supervisor--batch-transition store mid "delivered"))
      ('observed-unacknowledged (fleet-supervisor--message-transition store mid "turn-observed" (list :ack "timeout" :running-seen t))
                                (fleet-supervisor--batch-transition store mid "delivered"))
      ('rejected
       (fleet-supervisor--message-transition store mid "rejected" (append (list :code (plist-get r :code)) (plist-get r :evidence)))
       (fleet-supervisor--release-batch-for store mid)
       (when (member (plist-get m :origin) '("wake" "reminder"))
         (puthash (plist-get m :fleet-id) (format "wake rejected: %s" (or (plist-get r :code) (plist-get (plist-get r :evidence) :status))) fleet-supervisor--wake-incident))
       (unless (eq (plist-get r :code) 'lane-busy)
         (fleet-store-transaction store
           (fleet-store-append-event store :fleet-id (plist-get m :fleet-id) :task-id (plist-get m :task-id) :runtime-id rid :kind "message-rejected"
                                     :payload (list :message-id mid :origin (plist-get m :origin) :code (plist-get r :code))
                                     :actionable (not (member (plist-get m :origin) '("wake" "reminder")))))))
      (_ (fleet-supervisor--message-transition store mid "delivery-unknown" (plist-get r :evidence))
         (fleet-supervisor--freeze-batch-for store mid "held-unknown" "needs-reconciliation")))
    (when (member (plist-get m :origin) '("human" "commander"))
      (fleet-supervisor--sent-since-detail store m (plist-get r :outcome)))
    (fleet-supervisor--changed (plist-get m :fleet-id))))

(defun fleet-supervisor--sent-since-detail (store m outcome)
  "Append `sent since:' detail on the operator task of accepted message M."
  (when (and (plist-get m :task-id) (memq outcome '(accepted observed-unacknowledged)))
    (let ((task (fleet-store-get store "tasks" (plist-get m :task-id))))
      (when task
        (fleet-store-transaction store
          (fleet-store-update store "tasks" (plist-get task :id)
                              (list :detail (fleet-eca--clip (format "%s · sent since:%s" (or (plist-get task :detail) "") (fleet-eca--clip (or (plist-get m :text) "") 40)) 300))))))))

(defconst fleet-supervisor--reply-status-kinds
  '("task-done" "task-failed" "task-blocked" "decision-requested" "task-paused")
  "Event kinds that count as an operator's reply to a commander message.
The kinds `fleet-core-task-status' appends for phases done, failed,
blocked and needs-decision (actionable: they wake the commander by
themselves) and paused (not actionable, but a declared durable wait whose
deadline or probe brings the task back to its operator).  `task-working'
is deliberately absent: an
operator that answers a follow-up with a bare `working' and goes quiet is
exactly the silent reply this check exists for (stall study cbb881f0,
section 7.1).")

(defconst fleet-supervisor--reported-origins '("commander" "system")
  "Origins of operator messages whose turn must end with a status.
`system' is Fleet's own wait delivery (a deadline, a fired probe, a
horizon): the supervisor was deliberately not woken for it, so an operator
that reads it and goes quiet would otherwise strand the task unseen.")

(defun fleet-supervisor--check-turn-reported (store rt m)
  "Record `turn-unreported' when RT's turn on message M had no reply.
RT is an operator; M is from its commander or from Fleet itself
\(`fleet-supervisor--reported-origins').  Either is answered with a
`fleet_status'; chat text reaches nobody.  When no event of
`fleet-supervisor--reply-status-kinds' from RT's task and runtime has
`created_at' at or after M's, the commander is waiting on an answer that
never came and nothing would wake it (openclaw 2026-09-23, 7 h; fleet
lieutenant 13.6 h): append one actionable event carrying M's id, which
travels the ordinary `fleet-store-actionable-event-hook' wake path.  One
per message by construction, since a message finishes once; barren turns
never get here, they already record `turn-empty'/`turn-failed'.  No
timer, no threshold: the fact exists the moment the turn ends."
  (let ((tid (plist-get rt :task-id)) (rid (plist-get rt :id)))
    (when (and tid
               ;; Fleet's own context nudge or re-orientation is answered by a file
               ;; edit, not a status; nobody waits on a reply (design note 26).
               (not (fleet-supervisor-context-message-p m))
               ;; An urgent message ended this turn on purpose; its sender already knows.
               (zerop (fleet-store-scalar store "SELECT COUNT(*) FROM events WHERE kind = 'turn-interrupt-requested' AND runtime_id = ? AND payload LIKE ?"
                                          rid (format "%%\"in-flight-message-id\":\"%s\"%%" (plist-get m :id))))
               (zerop (apply #'fleet-store-scalar store
                             (format "SELECT COUNT(*) FROM events WHERE task_id = ? AND runtime_id = ? AND created_at >= ? AND kind IN (%s)"
                                     (mapconcat (lambda (_) "?") fleet-supervisor--reply-status-kinds ","))
                             tid rid (plist-get m :created-at) fleet-supervisor--reply-status-kinds)))
      (fleet-store-transaction store
        (fleet-store-append-event store :fleet-id (plist-get rt :fleet-id) :task-id tid :runtime-id rid
                                  :kind "turn-unreported" :source "eca" :actionable t
                                  :payload (list :message-id (plist-get m :id) :sent-at (plist-get m :created-at)
                                                 :origin (plist-get m :origin)
                                                 :detail (format "turn on %s ended without a status: %s"
                                                                 (if (equal (plist-get m :origin) "system") "Fleet's wait message" "your message")
                                                                 (fleet-eca--clip (or (plist-get m :text) "") 60))))))))

(defun fleet-supervisor--on-message-finished (store rt mid &optional barren)
  "Turn of message MID ended on RT; BARREN when it did nothing at all.
For wake messages check acknowledgment (one reminder, then hold); for a
commander message to an operator check that the turn reported."
  (let ((m (fleet-store-get store "messages" mid)))
    (when (and m (not barren) (member (plist-get m :origin) fleet-supervisor--reported-origins) (equal (plist-get rt :role) "operator"))
      (fleet-supervisor--check-turn-reported store rt m))
    (when (and m (member (plist-get m :origin) '("wake" "reminder")))
      (when-let* ((batch (fleet-store-query1 store "SELECT * FROM wake_batches WHERE message_id = ?" mid)))
        (let ((unacked (fleet-store-query store "SELECT id, event_id FROM event_receipts WHERE batch_id = ? AND state = 'claimed'" (plist-get batch :id))))
          (cond
           ((null unacked) (fleet-store-transaction store (fleet-store-update store "wake_batches" (plist-get batch :id) (fleet-store-touch (list :state "finished")))))
           ((eql 0 (plist-get batch :reminder-used))
            ;; One bounded protocol reminder for this batch, then no more model dispatch for it.
            (fleet-store-transaction store
              (fleet-store-update store "wake_batches" (plist-get batch :id) (fleet-store-touch (list :reminder-used 1 :state "queued"))))
            (let ((r (fleet-supervisor-enqueue store :fleet-id (plist-get rt :fleet-id) :target-runtime-id (plist-get rt :id) :origin "reminder" :sender "fleet"
                                               :text (format "Protocol reminder: your last turn ended with %d unacknowledged Fleet event(s) (%s). Call fleet_events_pending, handle them, then fleet_events_ack the exact ids. If you already acted, acknowledge with disposition \"already-handled\"."
                                                             (length unacked) (string-join (mapcar (lambda (u) (plist-get u :event-id)) unacked) ", ")))))
              (fleet-store-transaction store
                (fleet-store-update store "wake_batches" (plist-get batch :id) (fleet-store-touch (list :message-id (plist-get r :message-id)))))))
           (t
            (fleet-store-transaction store
              (fleet-store-update store "wake_batches" (plist-get batch :id) (fleet-store-touch (list :state "held")))
              (fleet-store-append-event store :fleet-id (plist-get rt :fleet-id) :runtime-id (plist-get rt :id) :kind "wake-batch-held"
                                        :payload (list :batch-id (plist-get batch :id) :unacknowledged (length unacked)))))))))))

;;;; Wake batches (design §9.2)

(defun fleet-supervisor--batch-transition (store mid state)
  "Set the batch carrying message MID to STATE."
  (when-let* ((b (fleet-store-query1 store "SELECT id FROM wake_batches WHERE message_id = ?" mid)))
    (fleet-store-transaction store (fleet-store-update store "wake_batches" (plist-get b :id) (fleet-store-touch (list :state state))))))

(defun fleet-supervisor--release-batch-for (store mid)
  "Pre-dispatch cancellation or definite rejection: claims return to pending."
  (when-let* ((b (fleet-store-query1 store "SELECT id FROM wake_batches WHERE message_id = ?" mid)))
    (fleet-store-transaction store
      (fleet-store-exec store "UPDATE event_receipts SET state = 'pending', batch_id = NULL, updated_at = ? WHERE batch_id = ? AND state = 'claimed'" (fleet-paths-now) (plist-get b :id))
      (fleet-store-update store "wake_batches" (plist-get b :id) (fleet-store-touch (list :state "released"))))))

(defun fleet-supervisor--freeze-batch-for (store mid receipt-state batch-state)
  "Delivery unknown: hold claims (RECEIPT-STATE) and mark the batch BATCH-STATE."
  (when-let* ((b (fleet-store-query1 store "SELECT id FROM wake_batches WHERE message_id = ?" mid)))
    (fleet-store-transaction store
      (fleet-store-exec store "UPDATE event_receipts SET state = ?, updated_at = ? WHERE batch_id = ? AND state = 'claimed'" receipt-state (fleet-paths-now) (plist-get b :id))
      (fleet-store-update store "wake_batches" (plist-get b :id) (fleet-store-touch (list :state batch-state))))))

(defun fleet-supervisor-kick (fleet-id reason)
  "Schedule a coalesced admission check for FLEET-ID because of REASON."
  (when (memq reason '(event human resume turn-end)) (remhash fleet-id fleet-supervisor--wake-incident))
  (when (and fleet-supervisor--store (fleet-supervisor-owner-p))
    (unless (gethash fleet-id fleet-supervisor--kick-timers)
      (puthash fleet-id (run-with-timer 0.2 nil (lambda ()
                                                  (remhash fleet-id fleet-supervisor--kick-timers)
                                                  (condition-case err
                                                      (fleet-supervisor-admit-wake fleet-supervisor--store fleet-id)
                                                    (error (message "fleet-supervisor: wake admission failed: %s" (error-message-string err))))))
               fleet-supervisor--kick-timers))))

(defun fleet-supervisor-wake-admission (store fleet-id)
  "Return nil when a wake may be dispatched for FLEET-ID.
Otherwise return a symbol naming the blocker."
  (let* ((fleet (fleet-store-get store "fleets" fleet-id))
         (rid (plist-get fleet :commander-runtime-id))
         (rt (and rid (fleet-store-get store "runtimes" rid)))
         (conn (and rid (fleet-eca-conn rid))))
    (cond
     ((null fleet) 'no-fleet)
     ((not (member (plist-get fleet :lifecycle) '("active"))) 'fleet-not-active)
     ((not (eql 1 (plist-get fleet :supervision))) 'supervision-paused)
     ((or (null rt) (not (equal (plist-get rt :lifecycle) "ready"))) 'commander-unavailable)
     ((or (null conn) (not (eq (fleet-eca-conn-state conn) 'ready))) 'commander-unavailable)
     ((gethash fleet-id fleet-supervisor--wake-incident) 'wake-incident)
     ((fleet-supervisor--lane-busy-p store rid conn) 'commander-busy)
     ((fleet-eca-conn-pending-question conn) 'commander-question)
     ((fleet-eca-conn-pending-approvals conn) 'commander-approval)
     ((fleet-eca-draft conn) 'human-draft)
     ((> (fleet-store-scalar store "SELECT COUNT(*) FROM messages WHERE target_runtime_id = ? AND state = 'queued'" rid) 0) 'queued-messages-first)
     ((= 0 (fleet-store-scalar store "SELECT COUNT(*) FROM event_receipts WHERE fleet_id = ? AND state IN ('pending','needs-reconciliation')" fleet-id)) 'nothing-pending)
     ;; Last, so it only ever names a supervisor that would otherwise be woken.
     ((fleet-supervisor-wake-cap-until store rid) 'wake-rate-capped)
     (t nil))))

(defun fleet-supervisor-wake-cap-until (store rid &optional now)
  "Float time at which supervisor runtime RID's wake cap admits a wake, or nil.
nil when the cap is off (`fleet-supervisor-wake-cap-per-hour' nil or 0) or
RID received fewer `wake'/`reminder' messages than the cap within the last
`fleet-supervisor-wake-cap-window-sec' before NOW (default: the current
time).  Otherwise the cap-th newest of those messages leaving the window is
when the next wake fits.  Every such message counts, delivered or not:
the cap bounds Fleet's attempts, and nothing it holds back is lost."
  (let ((cap fleet-supervisor-wake-cap-per-hour)
        (now (or now (float-time))))
    (when (and rid (integerp cap) (> cap 0))
      (let* ((since (format-time-string "%Y-%m-%dT%H:%M:%S.%3NZ" (- now fleet-supervisor-wake-cap-window-sec) t))
             (nth-newest (fleet-store-scalar store "SELECT created_at FROM messages WHERE target_runtime_id = ? AND origin IN ('wake','reminder') AND created_at >= ? ORDER BY created_at DESC LIMIT 1 OFFSET ?"
                                             rid since (1- cap)))
             (until (and nth-newest (fleet-paths-time-float nth-newest)
                         (+ (fleet-paths-time-float nth-newest) fleet-supervisor-wake-cap-window-sec))))
        (and until (> until now) until)))))

(defun fleet-supervisor-wake-capped-until (fleet-id)
  "Float time FLEET-ID's capped wake is next admitted, or nil when not capped.
As of the last admission or tick; for display only."
  (gethash fleet-id fleet-supervisor--wake-capped))

(defun fleet-supervisor-admit-wake (store fleet-id)
  "Claim pending receipts of FLEET-ID into one batch and queue a single wake.
The wake message is queued only if admitted.
Returns the message id or the blocker symbol."
  (let ((blocker (fleet-supervisor-wake-admission store fleet-id)))
    (if (eq blocker 'wake-rate-capped)
        (puthash fleet-id (fleet-supervisor-wake-cap-until store (plist-get (fleet-store-get store "fleets" fleet-id) :commander-runtime-id))
                 fleet-supervisor--wake-capped)
      (remhash fleet-id fleet-supervisor--wake-capped))
    (if blocker
        (progn (fleet-supervisor--changed fleet-id) blocker)
      (let* ((fleet (fleet-store-get store "fleets" fleet-id))
             (rid (plist-get fleet :commander-runtime-id))
             (receipts (fleet-store-pending-receipts store fleet-id '("pending" "needs-reconciliation") fleet-supervisor-wake-batch-limit))
             (batch (fleet-paths-uuid)) (mid (fleet-paths-uuid)) (now (fleet-paths-now)))
        (fleet-store-transaction store
          (fleet-store-insert store "wake_batches" (list :id batch :fleet-id fleet-id :message-id mid :runtime-id rid :state "queued" :created-at now :updated-at now))
          (dolist (r receipts)
            ;; Enforce one active claim per receipt even under reentrancy.
            (unless (= 1 (fleet-store-exec store "UPDATE event_receipts SET state = 'claimed', batch_id = ?, runtime_id = ?, updated_at = ? WHERE id = ? AND state IN ('pending','needs-reconciliation')"
                                           batch rid now (plist-get r :receipt-id)))
              (fleet-fail 'claim-race "Receipt claimed concurrently" :receipt (plist-get r :receipt-id))))
          (fleet-store-insert store "messages"
                              (list :id mid :sender "fleet" :fleet-id fleet-id :target-runtime-id rid :origin "wake"
                                    :text (fleet-supervisor--wake-text store receipts) :state "queued" :created-at now :updated-at now)))
        (fleet-supervisor--dispatch-lane store rid)
        (fleet-supervisor--changed fleet-id)
        mid))))

(defun fleet-supervisor--wake-text (store receipts)
  "Concise wake message listing RECEIPTS with facts and artifact pointers."
  (concat "Fleet events require your attention. Read them with fleet_events_pending, act, then fleet_events_ack the exact ids. Do not poll.\n\n"
          (mapconcat (lambda (r)
                       (let* ((task (and (plist-get r :task-id) (fleet-store-get store "tasks" (plist-get r :task-id))))
                              (payload (fleet-store-unjson (plist-get r :payload))))
                         (format "- event %s: %s%s%s%s%s"
                                 (plist-get r :event-id) (plist-get r :kind)
                                 (if task (format " · task `%s`" (plist-get task :name)) "")
                                 (if (plist-get payload :lieutenant)
                                     (format " · lieutenant `%s` %s%s%s%s" (plist-get payload :lieutenant) (plist-get payload :kind)
                                             (if (plist-get payload :outcome) (format " (%s)" (plist-get payload :outcome)) "")
                                             (if (plist-get payload :request-id) (format " · request `%s`" (plist-get payload :request-id)) "")
                                             (if (plist-get payload :tasks)
                                                 (format " · verified %s"
                                                         (mapconcat (lambda (tk) (format "`%s`" (plist-get tk :name))) (plist-get payload :tasks) ", "))
                                               ""))
                                   "")
                                 (if (plist-get payload :detail) (format " · %s" (fleet-eca--clip (plist-get payload :detail) 120)) "")
                                 (if (equal (plist-get r :state) "needs-reconciliation") " · (unresolved from a previous commander: inspect before acting)" ""))))
                     receipts "\n")))

(cl-defun fleet-supervisor-ack (store &key fleet-id receipt-ids outcome actor)
  "Acknowledge RECEIPT-IDS of FLEET-ID with OUTCOME by ACTOR.
RECEIPT-IDS are event ids or receipt ids.  Returns counts."
  (let ((acked 0) (unknown nil) (now (fleet-paths-now)))
    (fleet-store-transaction store
      (dolist (id receipt-ids)
        (let ((n (fleet-store-exec store "UPDATE event_receipts SET state = 'acknowledged', outcome = ?, acked_at = ?, updated_at = ? WHERE fleet_id = ? AND (id = ? OR event_id = ?) AND state <> 'acknowledged'"
                                   outcome now now fleet-id id id)))
          (if (> n 0) (cl-incf acked n) (push id unknown))))
      (fleet-store-append-event store :fleet-id fleet-id :kind "events-acknowledged" :actor actor
                                :payload (list :ids (vconcat receipt-ids) :outcome outcome))
      ;; Batches whose every receipt is acknowledged are finished.
      (fleet-store-exec store "UPDATE wake_batches SET state = 'finished', updated_at = ? WHERE fleet_id = ? AND state IN ('delivered','held','queued') AND NOT EXISTS (SELECT 1 FROM event_receipts r WHERE r.batch_id = wake_batches.id AND r.state <> 'acknowledged')" now fleet-id))
    (fleet-supervisor--changed fleet-id)
    (list :acknowledged acked :unknown (nreverse unknown))))

(defconst fleet-supervisor-started-actions-cap 50
  "Most `started-actions' rows one `fleet_events_pending' reply carries.")

;; Root commander 2026-10-22: every pending read carried the actor's 50
;; latest actions (~7-8 KB), almost all long finished, ~300 KB over one
;; runtime.  The list exists so a replacement resumes what its predecessor
;; started (design §9.1), so by default it keeps only what still needs
;; attention, judged from durable facts alone:
;; - outcome-unknown: no linked operation and no recorded result, or a
;;   linked operation row that does not exist.  `fleet-store-with-action'
;;   records the row and its result in the effect's transaction, so today
;;   only a nil result lands here; any future path that records an action
;;   before its outcome surfaces here until the outcome is written;
;; - in-flight: the operation is `running' or `blocked' (not terminal);
;;   an operation interrupted by a restart stays `running' or is failed by
;;   `fleet-core-resume-operations' with an actionable event;
;; - failed-unhandled: the operation failed and, in this fleet, an event
;;   about it (`events.operation_id') still awaits acknowledgment; or no
;;   such event ever reached this fleet (a crash between the failure and
;;   the parent's event) and the failure is not yet superseded by a later
;;   `done' operation of the same kind on the same task/fleet or archived
;;   (the `fleet-core-open-failed-operations' rule).  Acknowledging the
;;   failure event is the handling; no new acknowledgment concept.
;; A `done' operation, or a recorded result without an operation, is
;; finished and omitted.  INCLUDE-FINISHED returns the old full view.
(defconst fleet-supervisor--started-actions-sql
  "SELECT action_id, operation_id, kind, state, step, error, attention FROM (
     SELECT a.action_id, a.operation_id, o.kind, o.state, o.step, o.error, a.created_at,
            CASE
              WHEN a.operation_id IS NULL THEN (CASE WHEN a.result IS NULL THEN 'outcome-unknown' END)
              WHEN o.id IS NULL THEN 'outcome-unknown'
              WHEN o.state IN ('running','blocked') THEN 'in-flight'
              WHEN o.state = 'failed'
                   AND (EXISTS (SELECT 1 FROM events e JOIN event_receipts r ON r.event_id = e.id
                                 WHERE e.fleet_id = ? AND e.operation_id = o.id AND r.fleet_id = e.fleet_id
                                   AND r.state <> 'acknowledged')
                        OR (NOT EXISTS (SELECT 1 FROM events e JOIN event_receipts r ON r.event_id = e.id
                                         WHERE e.fleet_id = ? AND e.operation_id = o.id AND r.fleet_id = e.fleet_id)
                            AND NOT EXISTS (SELECT 1 FROM operations o2
                                             WHERE o2.kind = o.kind AND o2.state = 'done' AND o2.created_at > o.created_at
                                               AND COALESCE(o2.task_id, '') = COALESCE(o.task_id, '')
                                               AND COALESCE(o2.fleet_id, '') = COALESCE(o.fleet_id, ''))
                            AND NOT EXISTS (SELECT 1 FROM tasks t WHERE t.id = o.task_id AND t.lifecycle = 'archived')
                            AND NOT EXISTS (SELECT 1 FROM fleets f WHERE f.id = o.fleet_id AND f.lifecycle = 'archived')))
                THEN 'failed-unhandled'
            END AS attention
       FROM actions a LEFT JOIN operations o ON o.id = a.operation_id
      WHERE a.actor = ?)
   WHERE ? OR attention IS NOT NULL
   ORDER BY created_at DESC LIMIT ?"
  "Started actions of one actor; see the comment above for `attention'.
Parameters: fleet id, fleet id, actor, include-finished (0/1), cap.")

(defun fleet-supervisor-started-actions (store fleet-id &optional include-finished)
  "Actions of FLEET-ID's commander actor still needing attention, newest first.
Each row carries `attention' (outcome-unknown, in-flight, failed-unhandled).
With INCLUDE-FINISHED, finished actions too (their `attention' is nil).
At most `fleet-supervisor-started-actions-cap' rows either way.  The same
actor serves a root commander and a lieutenant; operators have no view."
  (fleet-store-query store fleet-supervisor--started-actions-sql
                     fleet-id fleet-id (fleet-core-actor-commander fleet-id)
                     (if include-finished 1 0) fleet-supervisor-started-actions-cap))

(defun fleet-supervisor-pending-for-commander (store fleet-id &optional limit include-finished)
  "Non-destructive view of unhandled receipts and started actions for FLEET-ID.
Started actions are those still needing attention unless INCLUDE-FINISHED
\(see `fleet-supervisor-started-actions')."
  (list :revision (fleet-store-snapshot-revision store)
        :events (mapcar (lambda (r) (list :event-id (plist-get r :event-id) :kind (plist-get r :kind) :task-id (plist-get r :task-id)
                                          :state (plist-get r :state) :payload (fleet-store-unjson (plist-get r :payload)) :created-at (plist-get r :created-at)))
                        (fleet-store-pending-receipts store fleet-id '("pending" "claimed" "held-unknown" "needs-reconciliation") (or limit 100)))
        :started-actions (fleet-supervisor-started-actions store fleet-id include-finished)))

(defun fleet-supervisor-on-commander-replaced (store fleet-id old-runtime-id)
  "Claims of OLD-RUNTIME-ID become needs-reconciliation.
Their evidence is retained."
  (fleet-store-transaction store
    (fleet-store-exec store "UPDATE event_receipts SET state = 'needs-reconciliation', updated_at = ? WHERE fleet_id = ? AND runtime_id = ? AND state IN ('claimed','held-unknown')" (fleet-paths-now) fleet-id old-runtime-id)
    (fleet-store-exec store "UPDATE wake_batches SET state = 'needs-reconciliation', updated_at = ? WHERE fleet_id = ? AND runtime_id = ? AND state IN ('queued','delivered','held')" (fleet-paths-now) fleet-id old-runtime-id)
    (fleet-store-exec store "UPDATE messages SET state = 'cancelled-before-dispatch', updated_at = ? WHERE fleet_id = ? AND target_runtime_id = ? AND state = 'queued'" (fleet-paths-now) fleet-id old-runtime-id))
  (remhash fleet-id fleet-supervisor--wake-incident))

;;;; Human sends

(defun fleet-supervisor--human-sink (conn envelope)
  "Admit a human message typed into CONN's chat.
Return non-nil on durable admission."
  (let ((store (fleet-supervisor-store)))
    (unless (fleet-supervisor-owner-p) (fleet-fail 'owner-unproven "This Emacs does not own Fleet; message not sent"))
    (let ((r (fleet-supervisor-enqueue store :fleet-id (fleet-eca-conn-fleet-id conn) :task-id (fleet-eca-conn-task-id conn)
                                       :target-runtime-id (fleet-eca-conn-runtime-id conn) :origin "human" :sender fleet-core-actor-human
                                       :text (plist-get envelope :text))))
      (fleet-supervisor--changed (fleet-eca-conn-fleet-id conn))
      ;; (:message-id ID :state STATE): the chat reports the real outcome.
      r)))

(cl-defun fleet-supervisor-send (store &key fleet-id task-id runtime-id text sender idempotency-key urgent)
  "Queue TEXT for RUNTIME-ID from SENDER.
Dashboard `s' and fleet_message_send share this.  URGENT (fleet_message_send
only) also stops the target's current turn, as dashboard `i' does; the
message keeps its FIFO place and the lane pump sends it after the turn ends.
Refused with no effect while a native tool approval is pending (the operator
already waits on the human); a replayed key never interrupts again."
  (let ((rt (or (fleet-store-get store "runtimes" runtime-id) (fleet-fail 'no-such-runtime "Unknown runtime" :runtime-id runtime-id))))
    (unless (equal (plist-get rt :lifecycle) "ready")
      (fleet-fail 'runtime-not-ready "Target runtime is not ready; it will not be restarted implicitly" :lifecycle (plist-get rt :lifecycle)))
    (let* ((task (and task-id (fleet-store-get store "tasks" task-id)))
           (conn (and urgent (not (fleet-store-query1 store "SELECT id FROM messages WHERE sender = ? AND idempotency_key = ?" sender idempotency-key))
                      (fleet-eca-conn runtime-id)))
           (turn (and conn (fleet-eca-conn-turn conn))))
      (when-let* ((pending (and conn (fleet-eca-conn-pending-approvals conn))))
        (fleet-fail 'approval-pending "A native tool approval is pending on the operator; nothing was queued or stopped. Tell the user, or resend without urgent"
                    :tool-ids pending :tools (mapcar (lambda (id) (fleet-eca-active-tool conn id)) pending)))
      (let ((r (fleet-supervisor-enqueue store :fleet-id fleet-id :task-id task-id :target-runtime-id runtime-id
                                         :origin (if (equal sender fleet-core-actor-human) "human" "commander") :sender sender
                                         :idempotency-key idempotency-key :text text :brief-revision (and task (plist-get task :brief-revision)))))
        (when (and turn (not (plist-get r :replayed)))
          (fleet-supervisor--interrupt-turn store rt conn turn sender (plist-get r :message-id)))
        r))))

(defun fleet-supervisor--interrupt-turn (store rt conn turn sender message-id)
  "Stop RT's in-flight TURN on CONN for urgent MESSAGE-ID from SENDER.
Records `turn-interrupt-requested', not actionable: only the commander of
RT's fleet may send urgently, and waking it for its own act would loop.
A running tool call may still finish; nothing is undone."
  (let ((tool (fleet-eca-active-tool conn)))
    (when (fleet-eca-request-cancel conn)
      (fleet-store-transaction store
        (fleet-store-append-event store :fleet-id (plist-get rt :fleet-id) :task-id (plist-get rt :task-id) :runtime-id (plist-get rt :id)
                                  :kind "turn-interrupt-requested" :source "rpc" :actor sender
                                  :payload (list :message-id message-id :in-flight-message-id (plist-get turn :message-id)
                                                 :active-tool tool))))))

;;;; Delegation between a root commander and its lieutenants (docs/lieutenants.md §4)

(defun fleet-supervisor--lieutenant-of (store fleet-id ref)
  "Lieutenant fleet REF (name or id) of root FLEET-ID, or signal `forbidden'."
  (let ((child (or (fleet-store-get store "fleets" ref) (fleet-store-fleet-by-name store ref fleet-id))))
    (unless (and child (equal (plist-get child :parent-id) fleet-id) (not (equal (plist-get child :lifecycle) "archived")))
      (fleet-fail 'forbidden "Not one of your lieutenants" :lieutenant ref))
    child))

(cl-defun fleet-supervisor-delegate (store &key fleet-id actor lieutenant subject text request-id idempotency-key)
  "Send TEXT from the commander ACTOR of FLEET-ID to LIEUTENANT (name or id).
Without REQUEST-ID a new request with SUBJECT is opened; with it, TEXT is a
follow-up on that open request.  Parent → child travels as an ordinary
`commander'-origin message on the lieutenant's lane, so lane admission,
hold-while-parked and truthful delivery states apply unchanged.  Idempotent
by (ACTOR, IDEMPOTENCY-KEY) through the message row, like `fleet_message_send';
no transaction spans the dispatch.  Returns (:request-id :message-id :state)."
  (when-let* ((m (and idempotency-key (fleet-store-query1 store "SELECT id, state FROM messages WHERE sender = ? AND idempotency_key = ?" actor idempotency-key))))
    (let ((req (fleet-store-query1 store "SELECT id FROM requests WHERE message_id = ?" (plist-get m :id))))
      (cl-return-from fleet-supervisor-delegate
        (list :request-id (or request-id (plist-get req :id)) :message-id (plist-get m :id) :state (plist-get m :state) :replayed t))))
  (let* ((parent (fleet-store-get store "fleets" fleet-id))
         (child (fleet-supervisor--lieutenant-of store fleet-id lieutenant))
         (rt-id (plist-get child :commander-runtime-id))
         (rt (and rt-id (fleet-store-get store "runtimes" rt-id)))
         (req (and request-id (fleet-store-get store "requests" request-id)))
         (now (fleet-paths-now)))
    (unless (and rt (equal (plist-get rt :lifecycle) "ready"))
      (fleet-fail 'runtime-not-ready "Lieutenant runtime is not ready; ask the user to restart it (M-x fleet-new root/child)"
                  :lieutenant (plist-get child :name) :lifecycle (and rt (plist-get rt :lifecycle))))
    (cond
     (request-id
      (unless (and req (equal (plist-get req :parent-fleet-id) fleet-id) (equal (plist-get req :child-fleet-id) (plist-get child :id)))
        (fleet-fail 'forbidden "Not your request to this lieutenant" :request-id request-id))
      (unless (equal (plist-get req :state) "open")
        (fleet-fail 'request-settled "Request already settled; open a new one for further work" :request-id request-id :outcome (plist-get req :outcome))))
     (t
      (when (or (null subject) (string-blank-p subject)) (fleet-fail 'invalid-request "subject required to open a request"))
      (setq request-id (fleet-paths-uuid))
      (fleet-store-transaction store
        (fleet-store-insert store "requests" (list :id request-id :parent-fleet-id fleet-id :child-fleet-id (plist-get child :id)
                                                   :subject subject :state "open" :created-at now :updated-at now))
        (fleet-store-append-event store :fleet-id (plist-get child :id) :kind "request-opened" :actor actor
                                  :payload (list :request-id request-id :subject subject)))))
    (let ((m (fleet-supervisor-enqueue store :fleet-id (plist-get child :id) :target-runtime-id rt-id :origin "commander" :sender actor
                                       :idempotency-key idempotency-key
                                       :text (format "## Request `%s` — %s\n%s from the commander of fleet `%s`. Report on it with `fleet_report` naming this request_id.\n\n%s"
                                                     request-id (or subject (plist-get req :subject))
                                                     (if req "Follow-up" "New request") (plist-get parent :name) text))))
      (unless req
        (fleet-store-transaction store
          (fleet-store-update store "requests" request-id (fleet-store-touch (list :message-id (plist-get m :message-id))))))
      (list :request-id request-id :message-id (plist-get m :message-id) :state (plist-get m :state)))))

(defun fleet-supervisor--report-as (task &optional verified)
  "Labelled text line stating TASK's state in a report's text.
VERIFIED says its result passed verification.  Used in refusals of
`task_ids', so the caller learns the form that still goes up at once."
  (format "\"Task `%s` (%s): %s\"" (plist-get task :name) (plist-get task :id)
          (pcase (plist-get task :phase)
            ((guard verified) "verified — <the result>")
            ("done" "operator reports done — UNVERIFIED, verifying now")
            ("blocked" "BLOCKED — <what blocks it>")
            ("needs-decision" "NEEDS DECISION — <the question>")
            ("failed" "FAILED — <what failed>")
            (phase (format "%s — UNVERIFIED" (or phase "not started"))))))

(cl-defun fleet-supervisor-report (store &key fleet-id actor kind text request-id outcome task-ids)
  "Record a report of KIND from lieutenant fleet FLEET-ID (actor ACTOR) upstream.
Appends an actionable `lieutenant-report' event to the parent fleet, whose
receipt wakes the root commander through the usual admission; `settled'
also closes the request with OUTCOME.  TASK-IDS (ids or names of this
fleet's tasks) name the verified results the report carries: each must
pass `fleet-core-task-verified-p' now, so naming a task is Fleet's
evidence that its result was verified, never the lieutenant's word.  An
unverified result, a blocker or a decision goes up earlier as TEXT with
no TASK-IDS.  Each named task gets a `task-reported' event binding the
digest of that exact result, which clears its obligation
(`fleet-store-task-report-owed').  The report carries the lieutenant's
TEXT only; Fleet adds task names, never result content, and never
settles anything a `progress' report names.  Pure store mutation:
callers wrap it in the keyed action.
Returns (:event-id :request-id :state :tasks)."
  (let* ((fleet (fleet-store-get store "fleets" fleet-id))
         (parent-id (plist-get fleet :parent-id))
         (req (and request-id (fleet-store-get store "requests" request-id)))
         (tasks nil))
    (unless parent-id (fleet-fail 'not-a-lieutenant "Only a lieutenant reports upstream" :fleet (plist-get fleet :name)))
    (dolist (ref (delete-dups (copy-sequence task-ids)))
      (let ((task (fleet-core-task store ref fleet-id)))
        (unless (equal (plist-get task :fleet-id) fleet-id)
          (fleet-fail 'forbidden "Task is not in your fleet" :task-id ref))
        ;; An id and a name may denote the same task.
        (unless (cl-find (plist-get task :id) tasks :key (lambda (x) (plist-get x :id)) :test #'equal)
          (push task tasks))))
    (setq tasks (nreverse tasks))
    ;; Refusals teach the labelled-text form, so the same facts still go up at once.
    (when (and tasks (equal kind "question"))
      (fleet-fail 'invalid-request
                  (format "A question names no task_ids: they carry verified results only. Ask again without task_ids and state each task in the text, e.g. %s. Name a task in task_ids on a progress or settled report once it is verified."
                          (mapconcat (lambda (task) (fleet-supervisor--report-as task (fleet-core-task-verified-p store task))) tasks "; "))
                  :tasks (vconcat (mapcar (lambda (task) (plist-get task :id)) tasks))
                  :report-as (vconcat (mapcar (lambda (task) (fleet-supervisor--report-as task (fleet-core-task-verified-p store task))) tasks))))
    (when-let* ((unverified (cl-remove-if (lambda (task) (fleet-core-task-verified-p store task)) tasks)))
      (fleet-fail 'deliverable-unverified
                  (format "task_ids names verified results only, and %s %s not verified. Report now without task_ids, stating it in the text: kind progress (question if you need a decision), e.g. %s. Name it in task_ids after you verify it."
                          (mapconcat (lambda (task) (format "`%s` (task %s, phase %s)" (plist-get task :name) (plist-get task :id) (plist-get task :phase))) unverified ", ")
                          (if (cdr unverified) "are" "is")
                          (mapconcat #'fleet-supervisor--report-as unverified "; "))
                  :task-id (plist-get (car unverified) :id) :task (plist-get (car unverified) :name) :phase (plist-get (car unverified) :phase)
                  :tasks (vconcat (mapcar (lambda (task) (plist-get task :id)) unverified))
                  :report-as (vconcat (mapcar #'fleet-supervisor--report-as unverified))))
    (when request-id
      (unless (and req (equal (plist-get req :child-fleet-id) fleet-id))
        (fleet-fail 'forbidden "Not a request addressed to you" :request-id request-id))
      (unless (equal (plist-get req :state) "open")
        (fleet-fail 'request-settled "Request already settled" :request-id request-id :outcome (plist-get req :outcome))))
    (when (equal kind "settled")
      (unless req (fleet-fail 'invalid-request "settled needs the request_id it settles"))
      (unless (member outcome '("done" "failed" "partial")) (fleet-fail 'invalid-request "settled needs outcome done, failed or partial")))
    (fleet-store-transaction store
      (when (equal kind "settled")
        (fleet-store-update store "requests" request-id (fleet-store-touch (list :state "settled" :outcome outcome :summary text))))
      (let* ((named (mapcar (lambda (task) (list :id (plist-get task :id) :name (plist-get task :name))) tasks))
             (eid (fleet-store-append-event store :fleet-id parent-id :kind "lieutenant-report" :actor actor :source "rpc" :actionable t
                                            :payload (list :lieutenant (plist-get fleet :name) :lieutenant-fleet-id fleet-id
                                                           :request-id request-id :subject (plist-get req :subject)
                                                           :kind kind :outcome outcome :detail text
                                                           :tasks (and named (vconcat named))))))
        (dolist (task tasks)
          (fleet-store-append-event store :fleet-id fleet-id :task-id (plist-get task :id) :kind "task-reported" :actor actor :source "rpc"
                                    :payload (list :report-event-id eid :request-id request-id :kind kind
                                                   :brief-revision (plist-get task :brief-revision)
                                                   :result-digest (fleet-store-task-result-digest
                                                                   task (fleet-store-query store "SELECT id, verified, verified_hash FROM artifacts WHERE task_id = ?" (plist-get task :id))))))
        (list :event-id eid :request-id request-id :state (cond ((equal kind "settled") "settled") (req "open") (t nil))
              :tasks (and named (vconcat named)))))))

(cl-defun fleet-supervisor-replace-lieutenant (store &key fleet-id actor lieutenant action-id callback)
  "Replace the runtime of LIEUTENANT (name or id) of root FLEET-ID on behalf of ACTOR.
The same non-cascading operation as `fleet-commander-replace' for one
supervisor: verified stop of the current runtime, its claims marked for
reconciliation, a successor booted with the handoff context.  Operators
and the root continue.  Refused while the lieutenant's turn is running
(`runtime-busy'): the commander asks it to write its handoff and end the
turn first.  Returns (:operation-id :lieutenant); completion reaches the
root as an actionable `lieutenant-replaced' or `lieutenant-replace-failed'
event.  Idempotent by ACTION-ID; the keyed part is the admission only,
no transaction spans the stop."
  (fleet-store-with-action store actor action-id (list :op "lieutenant-replace" :lieutenant lieutenant)
    (let* ((child (fleet-supervisor--lieutenant-of store fleet-id lieutenant))
           (cid (plist-get child :id))
           (old (plist-get child :commander-runtime-id))
           (rt (and old (fleet-store-get store "runtimes" old))))
      (unless (equal (plist-get child :lifecycle) "active")
        (fleet-fail 'fleet-not-active "Lieutenant is not active" :lifecycle (plist-get child :lifecycle)))
      (when (and rt (equal (plist-get rt :lifecycle) "ready") (equal (plist-get rt :turn-state) "running"))
        (fleet-fail 'runtime-busy "Lieutenant is mid-turn; ask it to write its handoff and end the turn, then retry" :runtime-id old))
      (when (> (fleet-store-scalar store "SELECT COUNT(*) FROM operations WHERE fleet_id = ? AND kind IN ('commander-start','lieutenant-replace') AND state = 'running'" cid) 0)
        (fleet-fail 'operation-in-progress "A start or replacement of this lieutenant is already running"))
      (let ((op (fleet-core-operation-begin store "lieutenant-replace" :fleet-id cid :runtime-id old :intent (list :parent-fleet-id fleet-id))))
        (cl-labels ((finish (state error)
                    (fleet-core-operation-finish store op :state state :error error)
                    (fleet-store-transaction store
                      (fleet-store-append-event store :fleet-id fleet-id :kind (if error "lieutenant-replace-failed" "lieutenant-replaced")
                                                :operation-id op :actor actor :actionable t
                                                :payload (list :lieutenant (plist-get child :name) :lieutenant-fleet-id cid :kind "replaced"
                                                               :detail (or error (format "lieutenant `%s` has a fresh runtime with its handoff context" (plist-get child :name))))))
                    (fleet-supervisor--changed fleet-id)
                    (when callback (funcall callback (fleet-store-get store "operations" op))))
                  (start ()
                    (when old (fleet-supervisor-on-commander-replaced store cid old))
                    (fleet-core-operation-step store op "starting-successor")
                    (condition-case err
                        (fleet-core-start-commander store cid :recovery-summary (fleet-core-recovery-summary store (fleet-store-get store "fleets" cid))
                                                    :callback (lambda (start-op)
                                                                (finish (plist-get start-op :state)
                                                                        (and (not (equal (plist-get start-op :state) "done"))
                                                                             (format "successor start: %s" (plist-get start-op :error))))))
                      (fleet-error (finish "failed" (format "successor start refused: %s" (fleet-error-string err)))))))
          (if (and rt (not (member (plist-get rt :lifecycle) '("stopped" "never-launched"))))
              (progn
                (fleet-core-operation-step store op "stopping-predecessor")
                (fleet-core-stop-commander store cid
                                           :callback (lambda (r)
                                                       (if (equal (plist-get r :lifecycle) "stopped")
                                                           (start)
                                                         (finish "failed" (format "predecessor stop verdict %s; nothing started" (plist-get r :verdict)))))))
            (start)))
        (list :operation-id op :lieutenant (plist-get child :name))))))

(provide 'fleet-supervisor)
;;; fleet-supervisor.el ends here
