;;; fleet-context-tests.el --- Context persistence: stale-handoff nudge, re-orientation -*- lexical-binding: t; -*-

;;; Commentary:

;; Design note 26 (wake-cost study §6.3/§6.4): after a state-changing turn
;; whose handoff file was not written Fleet reminds the runtime once; after
;; an observed compaction it resends the role doctrine and the handoff.

;;; Code:

(require 'ert)
(require 'fleet-supervisor)
(require 'fleet-test-fakes)
(require 'fleet-core-tests)
(require 'fleet-supervisor-tests)

(defun fleet-ctx-test-call (store rt-id operation &optional outcome)
  "Record a `tool-call' event for OPERATION by runtime RT-ID as the RPC layer does."
  (let ((rt (fleet-store-get store "runtimes" rt-id)))
    (fleet-store-transaction store
      (fleet-store-append-event store :fleet-id (plist-get rt :fleet-id) :task-id (plist-get rt :task-id) :runtime-id rt-id
                                :kind "tool-call" :source "rpc"
                                :payload (list :operation operation :role (plist-get rt :role) :outcome (or outcome "ok") :ms 1)))))

(defun fleet-ctx-test-age (file)
  "Create FILE when missing and set its modification time an hour back."
  (unless (file-exists-p file) (fleet-test-write file "# handoff\n"))
  (set-file-times file (time-subtract nil 3600)))

(defun fleet-ctx-test-finish (conn &optional usage)
  "Finish CONN's fake turn like a server idle, reporting USAGE."
  (when-let* ((turn (fleet-eca-conn-turn conn)))
    (setf (fleet-eca-conn-turn conn) nil)
    (fleet-eca--emit conn 'turn-idle-observed :message-id (plist-get turn :message-id) :source "fake"
                     :accepted (plist-get turn :accepted) :usage usage :submitted-at (plist-get turn :submitted-at))))

(defun fleet-ctx-test-system (store rid &optional kind)
  "Fleet's context messages to RID oldest first, narrowed by KIND."
  (cl-remove-if-not (lambda (m) (fleet-supervisor-context-message-p m kind))
                    (fleet-store-query store "SELECT * FROM messages WHERE target_runtime_id = ? AND origin = 'system' ORDER BY created_at" rid)))

(defun fleet-ctx-test-count (store kind)
  "Number of events of KIND."
  (fleet-store-scalar store "SELECT COUNT(*) FROM events WHERE kind = ?" kind))

(ert-deftest fleet-supervisor-context-nudge-once-for-a-stale-supervisor-turn ()
  "A commander turn with a successful mutating Fleet call and a
`commander/context.md' older than the turn records one non-actionable
`context-stale' and queues one `system' nudge, delivered on the commander
lane.  The nudge's own turn is not checked; ack-only and refused calls do
not count; an updated file and the owner switch suppress it."
  (fleet-sup-test-with
    (let* ((fid (fleet-core-test-fleet store)) (cid (fleet-sup-test-commander store fid))
           (conn (fleet-eca-conn cid))
           (ctx (expand-file-name "commander/context.md" (plist-get (fleet-store-get store "fleets" fid) :artifact-root)))
           (turn (lambda (text &rest ops)
                   ;; One human turn on the commander making OPS, then its end.
                   (should (fleet-supervisor--human-sink conn (list :text text)))
                   (fleet-sup-test-settle)
                   (should (equal text (plist-get (car fleet-test-fake-submissions) :text)))
                   (dolist (op ops) (if (consp op) (fleet-ctx-test-call store cid (car op) (cdr op)) (fleet-ctx-test-call store cid op)))
                   (fleet-test-fake-finish conn) (fleet-sup-test-settle))))
      (fleet-sup-test-settle)
      (setq fleet-test-fake-turn 'busy)
      (fleet-ctx-test-age ctx)
      (funcall turn "create the task" "fleet_snapshot" "fleet_task_create" "fleet_events_ack" "fleet_task_create")
      (should (= 1 (fleet-ctx-test-count store "context-stale")))
      (let ((ev (fleet-store-query1 store "SELECT * FROM events WHERE kind = 'context-stale'")))
        (should (eql 0 (plist-get ev :actionable)))
        (should (equal cid (plist-get ev :runtime-id)))
        (should (equal ["fleet_task_create"] (plist-get (fleet-store-unjson (plist-get ev :payload)) :operations))))
      (let ((nudges (fleet-ctx-test-system store cid 'nudge)))
        (should (= 1 (length nudges)))
        (should (string-match-p "fleet_task_create" (plist-get (car nudges) :text)))
        (should-not (string-match-p "fleet_events_ack" (plist-get (car nudges) :text)))
        (should (string-match-p "commander/context\\.md" (plist-get (car nudges) :text)))
        ;; `system' reaches a commander: it is the turn now in flight.
        (should (equal (plist-get (car nudges) :id) (plist-get (car fleet-test-fake-submissions) :message-id)))
        (should (member (plist-get (fleet-store-get store "messages" (plist-get (car nudges) :id)) :state) '("accepted" "turn-observed"))))
      ;; The turn answering the nudge mutates again without writing the file: not checked.
      (fleet-ctx-test-call store cid "fleet_message_send")
      (fleet-test-fake-finish conn) (fleet-sup-test-settle)
      (should (= 1 (fleet-ctx-test-count store "context-stale")))
      (should (= 1 (length (fleet-ctx-test-system store cid))))
      ;; Ack-only, read-only and refused mutations are not state changes.
      (funcall turn "anything new?" "fleet_events_pending" "fleet_events_ack" '("fleet_task_start" . "refused"))
      (should (= 1 (fleet-ctx-test-count store "context-stale")))
      ;; The file written during the turn: nothing to remind.
      (should (fleet-supervisor--human-sink conn '(:text "verify it")))
      (fleet-sup-test-settle)
      (fleet-ctx-test-call store cid "fleet_artifact_verify")
      (fleet-test-write ctx "# handoff\nverified\n")
      (fleet-test-fake-finish conn) (fleet-sup-test-settle)
      (should (= 1 (fleet-ctx-test-count store "context-stale")))
      ;; The owner switch turns the reminder off.
      (fleet-ctx-test-age ctx)
      (let ((fleet-context-nudge-enabled nil))
        (funcall turn "tear it down" "fleet_task_teardown"))
      (should (= 1 (fleet-ctx-test-count store "context-stale")))
      (should (= 1 (length (fleet-ctx-test-system store cid)))))))

(ert-deftest fleet-supervisor-context-nudge-for-a-stale-operator-progress ()
  "An operator turn with a successful `fleet_status' and a `progress.md' older
than the turn is nudged once on its own lane, scoped to the brief revision;
a commander's own mutation in the same period does not nudge the operator."
  (fleet-sup-test-with
    (let* ((fid (fleet-core-test-fleet store)) (cid (fleet-sup-test-commander store fid))
           (tid (plist-get (fleet-core-test-study store fid) :id)))
      (fleet-core-set-supervision store fid nil) ; keep wakes out of the commander lane
      (fleet-sup-test-settle)
      (fleet-core-test-start store tid)
      (fleet-sup-test-settle)
      (let* ((rid (fleet-core-test-runtime store tid)) (oconn (fleet-eca-conn rid))
             (task (fleet-store-get store "tasks" tid))
             (progress (expand-file-name "progress.md" (fleet-core-task-dir store task))))
        ;; the boot turn made no Fleet call: nothing
        (should (= 0 (fleet-ctx-test-count store "context-stale")))
        (setq fleet-test-fake-turn 'busy)
        (fleet-ctx-test-age progress)
        (fleet-supervisor-send store :fleet-id fid :task-id tid :runtime-id rid :text "status?" :sender (fleet-core-actor-commander fid))
        (fleet-sup-test-settle)
        (fleet-ctx-test-call store cid "fleet_task_create") ; another runtime's call
        (fleet-ctx-test-call store rid "fleet_status")
        (fleet-test-fake-finish oconn) (fleet-sup-test-settle)
        (should (= 1 (fleet-ctx-test-count store "context-stale")))
        (let ((nudges (fleet-ctx-test-system store rid 'nudge)))
          (should (= 1 (length nudges)))
          (should (equal tid (plist-get (car nudges) :task-id)))
          (should (eql (plist-get task :brief-revision) (plist-get (car nudges) :brief-revision)))
          (should (string-match-p "fleet_status" (plist-get (car nudges) :text)))
          (should (string-match-p "progress\\.md" (plist-get (car nudges) :text)))
          (should-not (string-match-p "fleet_task_create" (plist-get (car nudges) :text)))
          (should (equal (plist-get (car nudges) :id) (plist-get (car fleet-test-fake-submissions) :message-id))))
        ;; the operator answers by writing the file; nothing more
        (fleet-test-write progress "# Progress\nupdated\n")
        (fleet-test-fake-finish oconn) (fleet-sup-test-settle)
        (should (= 1 (fleet-ctx-test-count store "context-stale")))
        (should (= 0 (length (fleet-ctx-test-system store cid))))))))

(ert-deftest fleet-supervisor-context-reorientation-once-per-compaction ()
  "A fall of `session-tokens' by more than half between consecutive turns of
one runtime queues exactly one re-orientation: the role doctrine and the
current `commander/context.md', without the snapshot.  No drop, a rise,
missing usage and the re-orientation's own turn queue nothing."
  (fleet-sup-test-with
    (let* ((fid (fleet-core-test-fleet store)) (cid (fleet-sup-test-commander store fid))
           (conn (fleet-eca-conn cid))
           (ctx (expand-file-name "commander/context.md" (plist-get (fleet-store-get store "fleets" fid) :artifact-root)))
           (turn (lambda (text tokens)
                   (should (fleet-supervisor--human-sink conn (list :text text)))
                   (fleet-sup-test-settle)
                   (fleet-ctx-test-finish conn (and tokens (list :session-tokens tokens :session-cost "1.00")))
                   (fleet-sup-test-settle))))
      (fleet-sup-test-settle)
      (setq fleet-test-fake-turn 'busy)
      (fleet-test-write ctx "# handoff\nOPEN-THREAD-MARKER: the auth rollout waits on review\n")
      (funcall turn "one" 700000)
      (funcall turn "two" 600000)        ; -14%: no compaction
      (funcall turn "three" nil)         ; no usage: no evidence either way
      (funcall turn "four" 650000)       ; a rise
      (should (null (fleet-ctx-test-system store cid)))
      (should (= 0 (fleet-ctx-test-count store "context-compacted")))
      (funcall turn "five" 70000)        ; compacted
      (let ((re (fleet-ctx-test-system store cid 'reorient)))
        (should (= 1 (length re)))
        (should (= 1 (fleet-ctx-test-count store "context-compacted")))
        (let ((text (plist-get (car re) :text)))
          (should (string-match-p "ECA compacted this chat" text))
          (should (string-match-p "^# Fleet commander" text))
          (should (string-match-p "OPEN-THREAD-MARKER" text))
          (should-not (string-match-p "## Current snapshot" text))
          ;; small: doctrine plus context, well under ~10k tokens
          (should (< (length text) 40000)))
        ;; dispatched on the commander lane; its own turn compacts again: not re-oriented
        (should (equal (plist-get (car re) :id) (plist-get (car fleet-test-fake-submissions) :message-id)))
        (fleet-ctx-test-finish conn '(:session-tokens 20000))
        (fleet-sup-test-settle)
        (should (= 1 (length (fleet-ctx-test-system store cid 'reorient)))))
      (funcall turn "six" 90000)
      (should (= 1 (length (fleet-ctx-test-system store cid 'reorient))))
      (should (= 1 (fleet-ctx-test-count store "context-compacted"))))))

(ert-deftest fleet-supervisor-context-reorientation-of-an-operator-sends-brief-and-progress ()
  "An operator's re-orientation carries its doctrine, the current brief
revision and `progress.md'."
  (fleet-sup-test-with
    (let* ((fid (fleet-core-test-fleet store)) (_cid (fleet-sup-test-commander store fid))
           (tid (plist-get (fleet-core-test-study store fid) :id)))
      (fleet-core-set-supervision store fid nil)
      (fleet-sup-test-settle)
      (fleet-core-test-start store tid)
      (fleet-sup-test-settle)
      (let* ((rid (fleet-core-test-runtime store tid)) (oconn (fleet-eca-conn rid))
             (task (fleet-store-get store "tasks" tid)))
        (fleet-test-write (expand-file-name "progress.md" (fleet-core-task-dir store task)) "# Progress\nPROGRESS-MARKER\n")
        (setq fleet-test-fake-turn 'busy)
        (dolist (tokens '(400000 100000))
          (fleet-supervisor-send store :fleet-id fid :task-id tid :runtime-id rid :text "go on" :sender (fleet-core-actor-commander fid))
          (fleet-sup-test-settle)
          (fleet-ctx-test-finish oconn (list :session-tokens tokens))
          (fleet-sup-test-settle))
        (let ((re (fleet-ctx-test-system store rid 'reorient)))
          (should (= 1 (length re)))
          (should (eql (plist-get task :brief-revision) (plist-get (car re) :brief-revision)))
          (let ((text (plist-get (car re) :text)))
            (should (string-match-p "^# Fleet operator" text))
            (should (string-match-p "## Brief (immutable revision)" text))
            (should (string-match-p (regexp-quote "Goal: verify the widget.") text))
            (should (string-match-p "PROGRESS-MARKER" text))))))))

(ert-deftest fleet-supervisor-context-messages-never-count-as-unreported ()
  "A nudge or re-orientation answered by a file edit alone records no
`turn-unreported': nobody waits on a status for it.  The reported check
itself is exercised directly, so the guard holds whichever origins
`fleet-supervisor--on-message-finished' sends to it (the condition-waits
change adds `system'); an ordinary `system' message without a context key
still counts, showing the exclusion is the guard and not the origin."
  (fleet-sup-test-with
    (let* ((fid (fleet-core-test-fleet store)) (_cid (fleet-sup-test-commander store fid))
           (tid (plist-get (fleet-core-test-study store fid) :id)))
      (fleet-core-set-supervision store fid nil)
      (fleet-sup-test-settle)
      (fleet-core-test-start store tid)
      (fleet-sup-test-settle)
      (let* ((rid (fleet-core-test-runtime store tid)) (rt (fleet-store-get store "runtimes" rid))
             (queue (lambda (key)
                      (fleet-store-get store "messages"
                                       (plist-get (fleet-supervisor-enqueue store :fleet-id fid :task-id tid :target-runtime-id rid
                                                                            :origin "system" :sender "fleet" :idempotency-key key
                                                                            :text "x" :no-dispatch t)
                                                  :message-id))))
             (unreported (lambda () (fleet-ctx-test-count store "turn-unreported"))))
        (let ((nudge (funcall queue "context-nudge:m1")) (re (funcall queue "context-reorient:m2"))
              (plain (funcall queue "wait-deadline:w1")))
          (should (fleet-supervisor-context-message-p nudge))
          (should (fleet-supervisor-context-message-p re))
          (should-not (fleet-supervisor-context-message-p plain))
          (fleet-supervisor--check-turn-reported store rt nudge)
          (fleet-supervisor--check-turn-reported store rt re)
          (should (= 0 (funcall unreported)))
          (fleet-supervisor--check-turn-reported store rt plain)
          (should (= 1 (funcall unreported))))))))

(ert-deftest fleet-supervisor-context-doctrine-keeps-handoff-current-not-replace-for-size ()
  "Every role is told to keep its handoff current each state-changing turn and
that it is what survives ECA's compaction; replacement is no longer offered
as the answer to context size."
  (let ((case-fold-search t))
    (dolist (spec '(("commander" . "context\\.md") ("lieutenant" . "context\\.md") ("operator" . "progress\\.md")))
      (let ((text (replace-regexp-in-string "\n *" " " (fleet-core--prompt (car spec)))))
        (should (string-match-p "ECA compacts this chat automatically" text))
        (should (string-match-p (concat "`?" (cdr spec) "`? is what survives") text))
        (should-not (string-match-p "context is getting long" text))
        (should-not (string-match-p "ready to be replaced" text))))
    (let ((text (replace-regexp-in-string "\n *" " " (fleet-core--prompt "commander"))))
      (should (string-match-p "reminds you once" text))
      (should (string-match-p "do not need to ask for a replacement because your context is long" text))
      ;; replace stays, for doctrine or Fleet refresh
      (should (string-match-p "fleet-commander-replace" text))
      (should (string-match-p "fleet_lieutenant_replace" text)))))

(ert-deftest fleet-supervisor-context-doctrine-user-message-in-one-final-block ()
  "Root's chat buffer sometimes lost assistant text written before tool calls
while the final block always showed: the commander puts the whole user-facing
message in one block at the end of the turn; a lieutenant, whose user reads
only `fleet_report', puts it in one report."
  (let ((case-fold-search t)
        (commander (replace-regexp-in-string "\n *" " " (fleet-core--prompt "commander")))
        (lieutenant (replace-regexp-in-string "\n *" " " (fleet-core--prompt "lieutenant"))))
    (should (string-match-p "reliably sees only your final text block of a turn" commander))
    (should (string-match-p "in ONE block at the END of the turn, after all tool calls" commander))
    (should (string-match-p "restate any pending question in full" commander))
    (should (string-match-p "reliably sees only your `fleet_report`" lieutenant))
    (should (string-match-p "in ONE report" lieutenant))
    (should (string-match-p "restate any pending question in full" lieutenant))))

(provide 'fleet-context-tests)
;;; fleet-context-tests.el ends here
