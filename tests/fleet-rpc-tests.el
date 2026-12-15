;;; fleet-rpc-tests.el --- Tests for the local RPC socket -*- lexical-binding: t; -*-
;;; Code:

(require 'ert)
(require 'fleet-rpc)
(require 'fleet-supervisor-tests)

(defun fleet-rpc-test-call (raw &optional timeout)
  "Send RAW text to the socket and return the first reply line parsed (or raw string on parse failure)."
  (let* ((out "") (done nil)
         (proc (make-network-process :name "fleet-rpc-test" :family 'local :service (fleet-paths-socket) :noquery t
                                     :coding 'utf-8-unix
                                     :filter (lambda (_p s) (setq out (concat out s)) (when (string-match-p "\n" out) (setq done t)))
                                     :sentinel (lambda (_p _e) (setq done t)))))
    (process-send-string proc raw)
    (fleet-test-wait-for (lambda () done) (or timeout 10))
    (ignore-errors (delete-process proc))
    (or (ignore-errors (fleet-store-unjson (car (split-string out "\n" t)))) out)))

(defun fleet-rpc-test-req (operation &optional credential params key)
  "Call OPERATION with CREDENTIAL, PARAMS plist and idempotency KEY; return the parsed reply."
  (fleet-rpc-test-call (concat (fleet-store-json (append (list :protocolVersion 1 :id (fleet-paths-uuid) :operation operation :params (or params (make-hash-table)))
                                                         (and credential (list :credential credential))
                                                         (and key (list :idempotencyKey key))))
                               "\n")))

(defun fleet-rpc-test-token (runtime-id)
  "Read the credential token of RUNTIME-ID."
  (plist-get (fleet-store-unjson (fleet-paths-read-file (fleet-paths-credential-file runtime-id))) :token))

(defmacro fleet-rpc-test-with (&rest body)
  "Supervisor fakes plus a live RPC server."
  (declare (indent 0))
  `(fleet-sup-test-with
     (fleet-rpc-start)
     (unwind-protect (progn ,@body)
       (fleet-rpc-stop))))

(defun fleet-rpc-test-err (reply) "Error code string of REPLY or nil." (plist-get (plist-get reply :error) :code))

(ert-deftest fleet-rpc-socket-permissions-and-framing ()
  (fleet-rpc-test-with
    (should (= #o600 (file-modes (fleet-paths-socket))))
    (should (= #o700 (file-modes (fleet-paths-runtime-root))))
    (should (eq t (plist-get (plist-get (fleet-rpc-test-req "ping") :result) :ok)))
    (should (equal "invalid-request" (fleet-rpc-test-err (fleet-rpc-test-call "not json\n"))))
    (should (equal "invalid-request" (fleet-rpc-test-err (fleet-rpc-test-call "{\"protocolVersion\":2,\"id\":1,\"operation\":\"ping\",\"params\":{}}\n"))))
    (should (equal "unauthenticated" (fleet-rpc-test-err (fleet-rpc-test-req "tools_list"))))
    (should (equal "unknown-operation" (fleet-rpc-test-err (fleet-rpc-test-req "fleet_nope" "x"))))
    ;; oversize request refused explicitly
    (let ((fleet-rpc-max-line-bytes 2000))
      (should (equal "invalid-request" (fleet-rpc-test-err (fleet-rpc-test-call (concat (make-string 3000 ?a) "\n"))))))))

(ert-deftest fleet-rpc-role-scoped-tools-and-authority ()
  (fleet-rpc-test-with
    (let* ((fid (fleet-core-test-fleet store)) (cid (fleet-sup-test-commander store fid))
           (t1 (plist-get (fleet-core-test-study store fid "one") :id))
           (t2 (plist-get (fleet-core-test-study store fid "two") :id)))
      (fleet-core-test-start store t1) (fleet-core-test-start store t2)
      (let* ((ctok (fleet-rpc-test-token cid))
             (otok (fleet-rpc-test-token (fleet-core-test-runtime store t1)))
             (ctools (mapcar (lambda (tl) (plist-get tl :name)) (append (plist-get (plist-get (fleet-rpc-test-req "tools_list" ctok) :result) :tools) nil)))
             (otools (mapcar (lambda (tl) (plist-get tl :name)) (append (plist-get (plist-get (fleet-rpc-test-req "tools_list" otok) :result) :tools) nil))))
        (should (member "fleet_task_create" ctools))
        (should-not (member "fleet_status" ctools))
        (should (member "fleet_status" otools))
        (should-not (member "fleet_task_create" otools))
        (should-not (member "fleet_task_teardown" otools))
        ;; operator cannot use commander tools even by name
        (should (equal "forbidden" (fleet-rpc-test-err (fleet-rpc-test-req "fleet_task_create" otok '(:name "x" :kind "study" :brief "b") "k"))))
        ;; operator status with Unicode/multiline detail roundtrips
        (let ((r (fleet-rpc-test-req "fleet_status" otok '(:phase "working" :detail "línea 1\nlínea 2 — ünicode"))))
          (should (eq t (plist-get (plist-get r :result) :ok)))
          (should (string-match-p "ünicode" (plist-get (fleet-store-get store "tasks" t1) :detail))))
        ;; operator artifact registration lands on its own task regardless of task_id
        (let ((r (fleet-rpc-test-req "fleet_artifact_register" otok (list :kind "report" :rel_path "report.md" :task_id t2) "a1")))
          (should (equal t1 (plist-get (plist-get r :result) :task-id))))
        ;; schema validation
        (should (equal "invalid-request" (fleet-rpc-test-err (fleet-rpc-test-req "fleet_status" otok '(:phase "flying")))))
        (should (equal "invalid-request" (fleet-rpc-test-err (fleet-rpc-test-req "fleet_status" otok '(:detail "no phase")))))
        (should (equal "invalid-request" (fleet-rpc-test-err (fleet-rpc-test-req "fleet_status" otok '(:phase "working" :bogus 1)))))
        ;; 2026-09-17: every operator first sent the decision fields at the top level and was
        ;; refused with "unexpected parameter :question"; that shape now folds under `decision'.
        (let ((r (fleet-rpc-test-req "fleet_status" otok '(:phase "needs-decision" :detail "flat" :question "A or B?" :options ["A" "B"] :recommendation "A" :authority "human"))))
          (should (plist-get (plist-get r :result) :decision-id))
          (let* ((did (plist-get (plist-get r :result) :decision-id))
                 (d (fleet-store-get store "decisions" did)))
            (should (equal "A or B?" (plist-get d :question)))
            (should (equal "human" (plist-get d :authority)))
            ;; human authority: refused as a commander ruling, accepted as a relay of the owner's answer
            (should (equal "forbidden" (fleet-rpc-test-err (fleet-rpc-test-req "fleet_decision_resolve" ctok (list :decision_id did :answer "A") "h1"))))
            (should (eq t (plist-get (plist-get (fleet-rpc-test-req "fleet_decision_resolve" ctok (list :decision_id did :answer "A" :owner_approved t) "h2") :result) :ok)))
            (let ((d2 (fleet-store-get store "decisions" did)))
              (should (equal "resolved" (plist-get d2 :state)))
              (should (eq t (plist-get (fleet-store-unjson (plist-get d2 :evidence)) :owner-relayed))))
            (should (equal "human" (plist-get (fleet-store-unjson (plist-get (car (fleet-store-query store "SELECT * FROM events WHERE kind = 'decision-resolved' ORDER BY seq DESC LIMIT 1")) :payload)) :authority)))))
        ;; ...but only when `decision' is absent; a mixed shape is still a schema error
        (should (equal "invalid-request" (fleet-rpc-test-err (fleet-rpc-test-req "fleet_status" otok '(:phase "needs-decision" :decision (:question "q") :question "q2")))))
        ;; commander sibling control through another fleet's task is refused
        (let* ((f2 (fleet-core-test-fleet store "other")) (t3 (plist-get (fleet-core-test-study store f2 "three") :id)))
          (should (equal "forbidden" (fleet-rpc-test-err (fleet-rpc-test-req "fleet_task_start" ctok (list :task_id t3) "s1")))))
        ;; revoked credential is stale (token captured before the file is removed)
        (let ((tok2 (fleet-rpc-test-token (fleet-core-test-runtime store t2))))
          (fleet-core-revoke-credential store (fleet-core-test-runtime store t2))
          (should (equal "stale-runtime" (fleet-rpc-test-err (fleet-rpc-test-req "fleet_snapshot" tok2))))
          (should (equal "unauthenticated" (fleet-rpc-test-err (fleet-rpc-test-req "fleet_snapshot" "never-issued")))))))))

(ert-deftest fleet-rpc-root-commander-relays-the-humans-answer-into-a-lieutenants-decision ()
  "Lieutenant fleet 2026-09-19: a lieutenant's operator raised human-authority
decisions; the lieutenant was refused `owner_approved' (its user is the
commander) and the root commander was refused by fleet scope, so ten rows
stayed open after the human had answered.  The root commander now relays the
human's answer into its lieutenant's human-authority row; the row and event
record human authority by relay, the relaying commander and the lieutenant
fleet; the event is actionable for the lieutenant, which delivers.  Both
original refusals still hold, as do an unrelated commander, an operator, a
stale revision, a duplicate and a commander-authority row."
  (fleet-rpc-test-with
    (let* ((rid (fleet-core-test-fleet store "workshop"))
           (lid (plist-get (fleet-core-create-fleet store "frontend" :parent-id rid :charter "UI") :id))
           (other (fleet-core-test-fleet store "other"))
           (root-cid (fleet-sup-test-commander store rid))
           (lt-cid (fleet-sup-test-commander store lid))
           (other-cid (fleet-sup-test-commander store other))
           (tid (plist-get (fleet-core-test-study store lid "nav") :id)))
      (fleet-sup-test-settle)
      (fleet-core-test-start store tid)
      (let* ((rtok (fleet-rpc-test-token root-cid)) (ltok (fleet-rpc-test-token lt-cid)) (xtok (fleet-rpc-test-token other-cid))
             (otok (fleet-rpc-test-token (fleet-core-test-runtime store tid))))
        (setq fleet-test-fake-turn 'busy)
        (let* ((st (plist-get (fleet-rpc-test-req "fleet_status" otok '(:phase "needs-decision" :detail "?" :decision (:question "Delete the old branch?" :options ["yes" "no"] :recommendation "no" :authority "human"))) :result))
               (did (plist-get st :decision-id))
               (cst (plist-get (fleet-rpc-test-req "fleet_status" otok '(:phase "needs-decision" :detail "?" :decision (:question "Tabs or spaces?" :authority "commander"))) :result))
               (cdid (plist-get cst :decision-id))
               (rev (plist-get (fleet-store-get store "tasks" tid) :entity-revision))
               (open-p (lambda (id) (equal "open" (plist-get (fleet-store-get store "decisions" id) :state)))))
          (should (and did cdid))
          ;; Incident refusal 1: the lieutenant may not assert owner_approved; nor rule on a human row.
          (should (equal "forbidden" (fleet-rpc-test-err (fleet-rpc-test-req "fleet_decision_resolve" ltok (list :decision_id did :answer "no" :owner_approved t) "l1"))))
          (should (equal "forbidden" (fleet-rpc-test-err (fleet-rpc-test-req "fleet_decision_resolve" ltok (list :decision_id did :answer "no") "l2"))))
          ;; Incident refusal 2: the root commander without the human's answer is out of scope.
          (should (equal "forbidden" (fleet-rpc-test-err (fleet-rpc-test-req "fleet_decision_resolve" rtok (list :decision_id did :answer "no") "r1"))))
          ;; An unrelated root, an operator, and the lieutenant's commander-authority row from the root.
          (should (equal "forbidden" (fleet-rpc-test-err (fleet-rpc-test-req "fleet_decision_resolve" xtok (list :decision_id did :answer "no" :owner_approved t) "x1"))))
          (should (equal "forbidden" (fleet-rpc-test-err (fleet-rpc-test-req "fleet_decision_resolve" otok (list :decision_id did :answer "no" :owner_approved t) "o1"))))
          (should (equal "forbidden" (fleet-rpc-test-err (fleet-rpc-test-req "fleet_decision_resolve" rtok (list :decision_id cdid :answer "tabs" :owner_approved t) "r2"))))
          ;; A stale revision is refused before anything changes.
          (should (equal "revision-mismatch" (fleet-rpc-test-err (fleet-rpc-test-req "fleet_decision_resolve" rtok (list :decision_id did :answer "no" :owner_approved t :expected_revision (1+ rev)) "r3"))))
          (should (funcall open-p did))
          (should (= 0 (fleet-store-scalar store "SELECT COUNT(*) FROM events WHERE kind = 'decision-resolved'")))
          ;; The sanctioned path: the root relays the human's answer with owner_approved.
          (let ((r (plist-get (fleet-rpc-test-req "fleet_decision_resolve" rtok (list :decision_id did :answer "no — keep it" :owner_approved t :evidence "user said no in chat" :expected_revision rev) "r4") :result)))
            (should (eq t (plist-get r :ok)))
            (should (equal lid (plist-get r :fleet-id)))
            (should (equal "human" (plist-get r :authority)))
            (should (equal "frontend" (plist-get r :lieutenant)))
            (should (string-match-p "separate" (plist-get r :delivery))))
          (let* ((d (fleet-store-get store "decisions" did)) (ev (fleet-store-unjson (plist-get d :evidence))))
            (should (equal "resolved" (plist-get d :state)))
            (should (equal "no — keep it" (plist-get d :answer)))
            (should (equal (fleet-core-actor-commander rid) (plist-get d :resolved-by)))
            (should (eq t (plist-get ev :owner-relayed)))
            (should (equal root-cid (plist-get ev :relayed-by-runtime)))
            (should (equal rid (plist-get ev :relayed-by-fleet)))
            (should (equal lid (plist-get ev :lieutenant-fleet-id)))
            (should (equal "user said no in chat" (plist-get ev :text))))
          ;; The event lives in the lieutenant's fleet, names the relay, and is actionable there only.
          (let* ((e (car (fleet-store-query store "SELECT * FROM events WHERE kind = 'decision-resolved'")))
                 (payload (fleet-store-unjson (plist-get e :payload))))
            (should (equal lid (plist-get e :fleet-id)))
            (should (eql 1 (plist-get e :actionable)))
            (should (equal "human" (plist-get payload :authority)))
            (should (equal (fleet-core-actor-commander rid) (plist-get payload :resolved-by)))
            (should (equal root-cid (plist-get (plist-get payload :evidence) :relayed-by-runtime)))
            (should (= 1 (fleet-store-scalar store "SELECT COUNT(*) FROM event_receipts WHERE event_id = ? AND fleet_id = ?" (plist-get e :id) lid)))
            (should (cl-find (plist-get e :id) (append (plist-get (plist-get (fleet-rpc-test-req "fleet_events_pending" ltok) :result) :events) nil)
                             :key (lambda (x) (plist-get x :event-id)) :test #'equal))
            (should-not (cl-find (plist-get e :id) (append (plist-get (plist-get (fleet-rpc-test-req "fleet_events_pending" rtok) :result) :events) nil)
                                 :key (lambda (x) (plist-get x :event-id)) :test #'equal)))
          ;; Duplicate: same key replays, a new key is refused as closed.
          (should (eq t (plist-get (plist-get (fleet-rpc-test-req "fleet_decision_resolve" rtok (list :decision_id did :answer "no — keep it" :owner_approved t :evidence "user said no in chat" :expected_revision rev) "r4") :result) :ok)))
          (should (equal "decision-closed" (fleet-rpc-test-err (fleet-rpc-test-req "fleet_decision_resolve" rtok (list :decision_id did :answer "yes" :owner_approved t) "r5"))))
          (should (= 1 (fleet-store-scalar store "SELECT COUNT(*) FROM events WHERE kind = 'decision-resolved'")))
          ;; The lieutenant's own commander-authority row is still its own, and resolving it wakes nobody.
          (should (eq t (plist-get (plist-get (fleet-rpc-test-req "fleet_decision_resolve" ltok (list :decision_id cdid :answer "spaces") "l3") :result) :ok)))
          (should (= 1 (fleet-store-scalar store "SELECT COUNT(*) FROM events WHERE kind = 'decision-resolved' AND actionable = 1"))))))))

(ert-deftest fleet-rpc-lieutenant-reports-a-verified-result-before-teardown-over-the-socket ()
  "The report guardrail on the wire: a lieutenant's fleet_task_teardown of a
verified, unreported task on an open request is refused `report-pending';
fleet_report accepts `task_ids' as an array (and refuses another shape), and
after it the same teardown call is admitted."
  (fleet-rpc-test-with
    (let* ((rid (fleet-core-test-fleet store "workshop"))
           (lid (plist-get (fleet-core-create-fleet store "frontend" :parent-id rid :charter "UI") :id))
           (root-cid (fleet-sup-test-commander store rid))
           (lt-cid (fleet-sup-test-commander store lid)))
      (fleet-sup-test-settle)
      (let* ((ltok (fleet-rpc-test-token lt-cid))
             (req (plist-get (plist-get (fleet-rpc-test-req "fleet_delegate" (fleet-rpc-test-token root-cid) (list :lieutenant "frontend" :subject "nav" :text "Goal: nav") "d1") :result) :request-id))
             (tid (fleet-core-test-verified-study store lid "nav"))
             (report-tool (cl-find "fleet_report" (append (plist-get (plist-get (fleet-rpc-test-req "tools_list" ltok) :result) :tools) nil)
                                   :key (lambda (tl) (plist-get tl :name)) :test #'equal)))
        (should req)
        (should (plist-get (plist-get (plist-get report-tool :inputSchema) :properties) :task_ids))
        (let ((err (plist-get (fleet-rpc-test-req "fleet_task_teardown" ltok (list :task_id tid) "t1") :error)))
          (should (equal "report-pending" (plist-get err :code)))
          (should (equal (vector req) (plist-get (plist-get err :evidence) :open-requests))))
        ;; The obligation is visible in the lieutenant's snapshot on the wire.
        (let* ((fleets (plist-get (plist-get (fleet-rpc-test-req "fleet_snapshot" ltok) :result) :fleets))
               (task (aref (plist-get (aref fleets 0) :tasks) 0)))
          (should (equal tid (plist-get task :id)))
          (should (equal (vector req) (plist-get task :report-owed))))
        (should (equal "invalid-request" (fleet-rpc-test-err (fleet-rpc-test-req "fleet_report" ltok (list :kind "progress" :text "nav verified" :request_id req :task_ids "nav") "p0"))))
        ;; Naming an unverified result is refused with the labelled text to send instead.
        (let ((draft (plist-get (fleet-core-test-study store lid "draft") :id)))
          (fleet-core-test-start store draft)
          (fleet-core-task-status store :runtime-id (fleet-core-test-runtime store draft) :phase "done" :artifacts '((:kind "report" :rel-path "report.md")))
          (let ((err (plist-get (fleet-rpc-test-req "fleet_report" ltok (list :kind "progress" :text "draft done" :request_id req :task_ids (vector "draft")) "p0") :error)))
            (should (equal "deliverable-unverified" (plist-get err :code)))
            (should (string-match-p "Report now without task_ids" (plist-get err :message)))
            (should (string-match-p (regexp-quote (format "Task `draft` (%s): operator reports done — UNVERIFIED" draft)) (plist-get err :message)))))
        (let ((r (plist-get (fleet-rpc-test-req "fleet_report" ltok (list :kind "progress" :text "nav verified" :request_id req :task_ids (vector "nav")) "p1") :result)))
          (should (equal "open" (plist-get r :state)))
          (should (equal "nav" (plist-get (aref (plist-get r :tasks) 0) :name))))
        (let ((op (plist-get (plist-get (fleet-rpc-test-req "fleet_task_teardown" ltok (list :task_id tid) "t1") :result) :operation-id)))
          (should op)
          (should (equal "done" (plist-get (fleet-test-wait-op store op) :state))))
        (should (equal "open" (plist-get (fleet-store-get store "requests" req) :state)))))))

(ert-deftest fleet-rpc-external-job-refuses-another-tasks-job-id ()
  "F04: over the socket, an operator naming a sibling task's job id gets
`forbidden'; the sibling's record and its events are untouched, while the
owner's own update succeeds."
  (fleet-rpc-test-with
    (let* ((fid (fleet-core-test-fleet store))
           (t1 (plist-get (fleet-core-test-study store fid "one") :id))
           (t2 (plist-get (fleet-core-test-study store fid "two") :id)))
      (fleet-core-test-start store t1) (fleet-core-test-start store t2)
      (let* ((tok1 (fleet-rpc-test-token (fleet-core-test-runtime store t1)))
             (tok2 (fleet-rpc-test-token (fleet-core-test-runtime store t2)))
             (r (fleet-rpc-test-req "fleet_external_job" tok1 '(:system "ci" :job_ref "run/1" :state "running") "j1"))
             (jid (plist-get (plist-get r :result) :job-id)))
        (should jid)
        (let ((before (fleet-store-get store "external_jobs" jid))
              (events (fleet-store-scalar store "SELECT COUNT(*) FROM events WHERE kind = 'external-job'")))
          (should (equal "forbidden" (fleet-rpc-test-err (fleet-rpc-test-req "fleet_external_job" tok2 (list :job_id jid :state "cancelled") "j2"))))
          (should (equal before (fleet-store-get store "external_jobs" jid)))
          (should (= events (fleet-store-scalar store "SELECT COUNT(*) FROM events WHERE kind = 'external-job'"))))
        (should (eq t (plist-get (plist-get (fleet-rpc-test-req "fleet_external_job" tok1 (list :job_id jid :state "completed") "j3") :result) :ok)))
        (should (equal "completed" (plist-get (fleet-store-get store "external_jobs" jid) :state)))))))

(ert-deftest fleet-rpc-external-job-settle-is-a-scoped-keyed-commander-tool ()
  "Over the socket: `fleet_external_job_settle' is listed for commanders and
lieutenants, not operators.  The root commander settles a job its
lieutenant's stopped operator left running; while that operator is live, from
an unrelated root, from the lieutenant on its parent's job, or with a
non-terminal state or no reason, it is refused with nothing written.  The
same key replays without a second event; the lieutenant settles its own
fleet's job; the snapshot then lists no open job."
  (fleet-rpc-test-with
    (let* ((rid (fleet-core-test-fleet store "workshop"))
           (lid (plist-get (fleet-core-create-fleet store "frontend" :parent-id rid :charter "UI") :id))
           (other (fleet-core-test-fleet store "other"))
           (root-cid (fleet-sup-test-commander store rid))
           (lt-cid (fleet-sup-test-commander store lid))
           (other-cid (fleet-sup-test-commander store other))
           (tl (plist-get (fleet-core-test-study store lid "nav") :id))
           (tr (plist-get (fleet-core-test-study store rid "core") :id)))
      (fleet-sup-test-settle)
      (fleet-core-test-start store tl) (fleet-core-test-start store tr)
      (let* ((rtok (fleet-rpc-test-token root-cid)) (ltok (fleet-rpc-test-token lt-cid)) (xtok (fleet-rpc-test-token other-cid))
             (rtl (fleet-core-test-runtime store tl)) (rtr (fleet-core-test-runtime store tr))
             (otok (fleet-rpc-test-token rtl))
             (register (lambda (tok ref key) (plist-get (plist-get (fleet-rpc-test-req "fleet_external_job" tok (list :system "ci" :job_ref ref :state "running") key) :result) :job-id)))
             (j1 (funcall register otok "run/1" "j1"))
             (j2 (funcall register otok "run/2" "j2"))
             (jr (funcall register (fleet-rpc-test-token rtr) "run/root" "j3"))
             (names (lambda (tok) (mapcar (lambda (tl) (plist-get tl :name)) (append (plist-get (plist-get (fleet-rpc-test-req "tools_list" tok) :result) :tools) nil))))
             (settles (lambda () (fleet-store-scalar store "SELECT COUNT(*) FROM events WHERE kind = 'external-job' AND payload LIKE '%settled-by%'")))
             (args (list :job_id j1 :state "completed" :reason "gh run view: success")))
        (should (and j1 j2 jr))
        (should (member "fleet_external_job_settle" (funcall names rtok)))
        (should (member "fleet_external_job_settle" (funcall names ltok)))
        (should-not (member "fleet_external_job_settle" (funcall names otok)))
        (should (equal "forbidden" (fleet-rpc-test-err (fleet-rpc-test-req "fleet_external_job_settle" otok args "o1"))))
        ;; The lieutenant's operator is live: it owns its jobs.
        (let ((err (plist-get (fleet-rpc-test-req "fleet_external_job_settle" rtok args "r1") :error)))
          (should (equal "runtime-not-stopped" (plist-get err :code)))
          (should (equal rtl (plist-get (aref (plist-get (plist-get err :evidence) :runtimes) 0) :runtime-id))))
        (fleet-core-test-stop-runtime store rtl)
        (fleet-core-test-stop-runtime store rtr)
        ;; Scope and argument refusals.
        (should (equal "forbidden" (fleet-rpc-test-err (fleet-rpc-test-req "fleet_external_job_settle" xtok args "x1"))))
        (should (equal "forbidden" (fleet-rpc-test-err (fleet-rpc-test-req "fleet_external_job_settle" ltok (list :job_id jr :state "cancelled" :reason "not mine") "l1"))))
        (should (equal "invalid-request" (fleet-rpc-test-err (fleet-rpc-test-req "fleet_external_job_settle" rtok (list :job_id j1 :state "running" :reason "r") "r2"))))
        (should (equal "invalid-request" (fleet-rpc-test-err (fleet-rpc-test-req "fleet_external_job_settle" rtok (list :job_id j1 :state "completed") "r3"))))
        (should (equal "invalid-request" (fleet-rpc-test-err (fleet-rpc-test-req "fleet_external_job_settle" rtok (list :job_id j1 :state "completed" :reason "") "r4"))))
        (should (equal "invalid-request" (fleet-rpc-test-err (fleet-rpc-test-req "fleet_external_job_settle" rtok args))))
        (should (equal "no-such-job" (fleet-rpc-test-err (fleet-rpc-test-req "fleet_external_job_settle" rtok (list :job_id "nope" :state "failed" :reason "r") "r5"))))
        (should (equal "running" (plist-get (fleet-store-get store "external_jobs" j1) :state)))
        (should (equal "running" (plist-get (fleet-store-get store "external_jobs" jr) :state)))
        (should (= 0 (funcall settles)))
        (should (= 2 (length (plist-get (aref (plist-get (plist-get (fleet-rpc-test-req "fleet_snapshot" ltok) :result) :fleets) 0) :open-external-jobs))))
        ;; The root settles its lieutenant's orphan; the same key replays.
        (let ((r (plist-get (fleet-rpc-test-req "fleet_external_job_settle" rtok args "r6") :result)))
          (should (eq t (plist-get r :ok)))
          (should (equal lid (plist-get r :fleet-id)))
          (should (equal (fleet-core-actor-commander rid) (plist-get r :settled-by)))
          (let ((again (plist-get (fleet-rpc-test-req "fleet_external_job_settle" rtok args "r6") :result)))
            (should (eq t (plist-get again :replayed)))
            (should (equal (plist-get r :event-id) (plist-get again :event-id)))))
        (should (= 1 (funcall settles)))
        (should (equal "action-payload-mismatch" (fleet-rpc-test-err (fleet-rpc-test-req "fleet_external_job_settle" rtok (list :job_id j1 :state "failed" :reason "other") "r6"))))
        (should (equal "job-terminal" (fleet-rpc-test-err (fleet-rpc-test-req "fleet_external_job_settle" rtok args "r7"))))
        (let ((p (fleet-store-unjson (plist-get (fleet-store-query1 store "SELECT payload FROM events WHERE kind = 'external-job' AND payload LIKE '%settled-by%'") :payload))))
          (should (equal "gh run view: success" (plist-get p :reason)))
          (should (equal root-cid (plist-get p :settled-by-runtime)))
          (should (equal rid (plist-get p :settled-by-fleet))))
        ;; The lieutenant settles its own fleet's job; its snapshot lists none open.
        (should (equal (fleet-core-actor-commander lid)
                       (plist-get (plist-get (fleet-rpc-test-req "fleet_external_job_settle" ltok (list :job_id j2 :state "cancelled" :reason "abandoned: operator stopped before the run") "l2") :result) :settled-by)))
        (should (= 2 (funcall settles)))
        (should (member (plist-get (aref (plist-get (plist-get (fleet-rpc-test-req "fleet_snapshot" ltok) :result) :fleets) 0) :open-external-jobs)
                        '(nil [])))
        ;; The root's own orphan is listed in its snapshot with the id the tool takes.
        (let ((open (plist-get (aref (plist-get (plist-get (fleet-rpc-test-req "fleet_snapshot" rtok) :result) :fleets) 0) :open-external-jobs)))
          (should (= 1 (length open)))
          (should (equal jr (plist-get (aref open 0) :id)))
          (should (equal "core" (plist-get (aref open 0) :task))))
        ;; The refusals are visible in telemetry with their codes.
        (should (= 1 (fleet-store-scalar store "SELECT COUNT(*) FROM events WHERE kind = 'tool-call' AND payload LIKE '%\"code\":\"runtime-not-stopped\"%'")))))))

(ert-deftest fleet-rpc-wait-returns-terminal-job-state-and-refuses-bad-deadlines ()
  "openclaw 2026-09-19: over the socket, `fleet_wait' on one's own external job
that is already terminal does not pause and answers with the job's state and
disposition; a deadline beyond the maximum or not ISO-8601 is refused with a
stable code; another task's job id is `forbidden'.  `fleet_status paused'
follows the same rules through the same core path."
  (fleet-rpc-test-with
    (let* ((fleet-wait-deadline-max-sec 3600)
           (fid (fleet-core-test-fleet store))
           (t1 (plist-get (fleet-core-test-study store fid "one") :id))
           (t2 (plist-get (fleet-core-test-study store fid "two") :id)))
      (fleet-core-test-start store t1) (fleet-core-test-start store t2)
      (let* ((tok1 (fleet-rpc-test-token (fleet-core-test-runtime store t1)))
             (tok2 (fleet-rpc-test-token (fleet-core-test-runtime store t2)))
             (soon (fleet-core-test-iso 600))
             (jid (plist-get (plist-get (fleet-rpc-test-req "fleet_external_job" tok1 '(:system "ci" :job_ref "run/1" :state "running") "j1") :result) :job-id)))
        (should jid)
        ;; running: pauses as declared
        (let ((r (plist-get (fleet-rpc-test-req "fleet_wait" tok1 (list :reason "CI run 1" :deadline soon :job_id jid)) :result)))
          (should (equal "paused" (plist-get r :phase)))
          (should (equal "paused" (plist-get (fleet-store-get store "tasks" t1) :phase)))
          (should (equal jid (plist-get (fleet-store-get store "tasks" t1) :wait-job-id))))
        (fleet-rpc-test-req "fleet_status" tok1 '(:phase "working" :detail "result read"))
        ;; completed: the tool answers instead of parking the task
        (should (eq t (plist-get (plist-get (fleet-rpc-test-req "fleet_external_job" tok1 (list :job_id jid :state "completed" :disposition "merged") "j2") :result) :ok)))
        (let ((r (plist-get (fleet-rpc-test-req "fleet_wait" tok1 (list :reason "CI run 1" :deadline soon :job_id jid)) :result)))
          (should (eq t (plist-get r :ok)))
          (should (eq :false (plist-get r :paused)))
          (should (equal "working" (plist-get r :phase)))
          (should (equal "completed" (plist-get r :job-state)))
          (should (equal "merged" (plist-get r :disposition)))
          (should (string-match-p "already completed" (plist-get r :message))))
        (should (equal "working" (plist-get (fleet-store-get store "tasks" t1) :phase)))
        (let ((r (plist-get (fleet-rpc-test-req "fleet_status" tok1 (list :phase "paused" :detail "waiting" :wait (list :reason "CI run 1" :deadline soon :job_id jid))) :result)))
          (should (eq :false (plist-get r :paused)))
          (should (equal "completed" (plist-get r :job-state))))
        (should (equal "working" (plist-get (fleet-store-get store "tasks" t1) :phase)))
        ;; refusals: deadline bound, malformed deadline, another task's job
        (should (equal "wait-deadline-too-far" (fleet-rpc-test-err (fleet-rpc-test-req "fleet_wait" tok1 (list :reason "long" :deadline (fleet-core-test-iso (* 2 3600)))))))
        (should (equal "wait-deadline-too-far" (fleet-rpc-test-err (fleet-rpc-test-req "fleet_status" tok1 (list :phase "paused" :wait (list :reason "long" :deadline (fleet-core-test-iso (* 2 3600))))))))
        (should (equal "invalid-wait" (fleet-rpc-test-err (fleet-rpc-test-req "fleet_wait" tok1 '(:reason "bad" :deadline "in 14 minutes")))))
        (should (equal "forbidden" (fleet-rpc-test-err (fleet-rpc-test-req "fleet_wait" tok2 (list :reason "theirs" :deadline soon :job_id jid)))))
        (should (equal "working" (plist-get (fleet-store-get store "tasks" t1) :phase)))
        (should-not (equal "paused" (plist-get (fleet-store-get store "tasks" t2) :phase)))
        (should (= 0 (fleet-store-scalar store "SELECT COUNT(*) FROM events WHERE kind = 'task-paused' AND task_id = ?" t2)))
        ;; the refusals are visible in telemetry with their codes
        (should (= 1 (fleet-store-scalar store "SELECT COUNT(*) FROM events WHERE kind = 'tool-call' AND payload LIKE '%\"code\":\"invalid-wait\"%'")))
        (should (= 2 (fleet-store-scalar store "SELECT COUNT(*) FROM events WHERE kind = 'tool-call' AND payload LIKE '%\"code\":\"wait-deadline-too-far\"%'")))))))

(ert-deftest fleet-rpc-wait-probe-validation-horizon-and-kill-switch ()
  "Report §4.1 over the socket.  `fleet_wait' and `fleet_status' `wait' take
an optional `probe'; with one the deadline is a horizon of up to
`fleet-wait-probe-horizon-max-sec', without one the 1-hour cap holds.  argv
must be a non-empty string array, every_sec >= 60, backoff >= 1.0,
max_every_sec >= every_sec, timeout_sec 1..60, no unknown field; each is
refused with `invalid-wait' and nothing is written.  With
`fleet-wait-probes-enabled' nil a probe wait is `probes-disabled'."
  (fleet-rpc-test-with
    (let* ((fid (fleet-core-test-fleet store))
           (tid (plist-get (fleet-core-test-study store fid "one") :id)))
      (fleet-core-test-start store tid)
      (let* ((tok (fleet-rpc-test-token (fleet-core-test-runtime store tid)))
             (day2 (fleet-core-test-iso (* 2 24 3600)))
             (paused (lambda () (fleet-store-scalar store "SELECT COUNT(*) FROM events WHERE kind = 'task-paused' AND task_id = ?" tid)))
             (ok-probe (list :argv ["sh" "-c" "test -e /nonexistent"] :every_sec 900 :backoff 1.5 :max_every_sec 3600 :timeout_sec 20)))
        ;; refusals, nothing written
        (dolist (bad (list (list :argv [])
                           (list :argv "sh -c true")
                           (list :argv ["sh" 7])
                           (list :argv [""])
                           (list :every_sec 600)
                           (list :argv ["true"] :every_sec 59)
                           (list :argv ["true"] :every_sec 90.5)
                           (list :argv ["true"] :backoff 0.5)
                           (list :argv ["true"] :every_sec 600 :max_every_sec 300)
                           (list :argv ["true"] :timeout_sec 61)
                           (list :argv ["true"] :timeout_sec 0)
                           (list :argv ["true"] :shell t)))
          (should (equal "invalid-wait" (fleet-rpc-test-err (fleet-rpc-test-req "fleet_wait" tok (list :reason "x" :deadline day2 :probe bad))))))
        (should (= 0 (funcall paused)))
        ;; the horizon cap: 2 days is fine with a probe, 4 days is not; without a probe 2 days is too far
        (should (equal "wait-deadline-too-far" (fleet-rpc-test-err (fleet-rpc-test-req "fleet_wait" tok (list :reason "x" :deadline (fleet-core-test-iso (* 4 24 3600)) :probe ok-probe)))))
        (let ((err (plist-get (fleet-rpc-test-req "fleet_wait" tok (list :reason "x" :deadline day2)) :error)))
          (should (equal "wait-deadline-too-far" (plist-get err :code)))
          (should (eql 3600 (plist-get (plist-get err :evidence) :max-sec))))
        (let ((fleet-wait-probe-horizon-max-sec 3600))
          (should (equal "wait-deadline-too-far" (fleet-rpc-test-err (fleet-rpc-test-req "fleet_wait" tok (list :reason "x" :deadline day2 :probe ok-probe))))))
        ;; kill switch
        (let ((fleet-wait-probes-enabled nil))
          (should (equal "probes-disabled" (fleet-rpc-test-err (fleet-rpc-test-req "fleet_wait" tok (list :reason "x" :deadline day2 :probe ok-probe)))))
          (should (equal "probes-disabled" (fleet-rpc-test-err (fleet-rpc-test-req "fleet_status" tok (list :phase "paused" :wait (list :reason "x" :deadline day2 :probe ok-probe)))))))
        (should (= 0 (funcall paused)))
        ;; accepted: the normalized probe is in the payload, the schedule in the detail
        (let ((r (plist-get (fleet-rpc-test-req "fleet_wait" tok (list :reason "settle run" :deadline day2 :probe ok-probe)) :result)))
          (should (equal "paused" (plist-get r :phase))))
        (let* ((task (fleet-store-get store "tasks" tid))
               (p (fleet-store-unjson (plist-get (fleet-store-query1 store "SELECT payload FROM events WHERE kind = 'task-paused' AND task_id = ?" tid) :payload)))
               (probe (plist-get (plist-get p :wait) :probe)))
          (should (equal day2 (plist-get task :wait-deadline)))
          (should (equal ["sh" "-c" "test -e /nonexistent"] (plist-get probe :argv)))
          (should (eql 900 (plist-get probe :every-sec)))
          (should (= 1.5 (plist-get probe :backoff)))
          (should (eql 3600 (plist-get probe :max-every-sec)))
          (should (eql 20 (plist-get probe :timeout-sec)))
          (should (eql 900 (plist-get (fleet-core-probe-state (plist-get task :detail)) :every)))
          (should (equal "waiting: settle run" (plist-get (fleet-core-probe-state (plist-get task :detail)) :tail))))
        ;; defaults through fleet_status, and the detail the operator gave is kept as the tail
        (should (equal "paused" (plist-get (plist-get (fleet-rpc-test-req "fleet_status" tok (list :phase "paused" :detail "watching CI" :wait (list :reason "CI" :deadline day2 :probe (list :argv ["true"])))) :result) :phase)))
        (let* ((p (fleet-store-unjson (plist-get (fleet-store-query1 store "SELECT payload FROM events WHERE kind = 'task-paused' AND task_id = ? ORDER BY seq DESC LIMIT 1" tid) :payload)))
               (probe (plist-get (plist-get p :wait) :probe))
               (st (fleet-core-probe-state (plist-get (fleet-store-get store "tasks" tid) :detail))))
          (should (eql 600 (plist-get probe :every-sec)))
          (should (= 1.0 (plist-get probe :backoff)))
          (should (null (plist-get probe :max-every-sec)))
          (should (eql 30 (plist-get probe :timeout-sec)))
          (should (equal "watching CI" (plist-get st :tail))))
        ;; the schema advertises the probe to operators
        (let* ((fleet-rpc--tools nil)
               (wait (cl-find "fleet_wait" (fleet-rpc-tools-for-role "operator") :key (lambda (tool) (plist-get tool :name)) :test #'equal))
               (probe (plist-get (plist-get (plist-get wait :inputSchema) :properties) :probe)))
          (should probe)
          (should (eql 60 (plist-get (plist-get (plist-get probe :properties) :every_sec) :minimum)))
          (should (eql 60 (plist-get (plist-get (plist-get probe :properties) :timeout_sec) :maximum)))
          (should-not (string-match-p "watchdog" (plist-get wait :description))))))))

(ert-deftest fleet-rpc-brief-path-reads-a-file-under-the-fleet-directory ()
  "Live run 2026-09-17: a commander could not fit a 6k brief and the other
arguments into one tool call.  brief_path keeps the call small; the file must
be the commander's own (under its fleet directory) and exactly one of the two
forms is accepted."
  (fleet-rpc-test-with
    (let* ((fid (fleet-core-test-fleet store)) (cid (fleet-sup-test-commander store fid))
           (ctok (fleet-rpc-test-token cid))
           (root (plist-get (fleet-store-get store "fleets" fid) :artifact-root))
           (rel "commander/briefs/parser.md")
           (file (expand-file-name rel root))
           (outside (expand-file-name "outside-brief.md" fleet-test--roots)))
      (fleet-sup-test-settle)
      (make-directory (file-name-directory file) t)
      (fleet-test-write file (concat fleet-test-brief "\nfrom file\n"))
      (fleet-test-write outside fleet-test-brief)
      ;; neither form: refused by Fleet (the schema no longer hard-requires brief, so the refusal is ours and logged)
      (should (equal "invalid-request" (fleet-rpc-test-err (fleet-rpc-test-req "fleet_task_create" ctok (list :name "parser" :kind "study" :model_reason "test default") "k0"))))
      ;; both forms: refused
      (should (equal "invalid-request" (fleet-rpc-test-err (fleet-rpc-test-req "fleet_task_create" ctok (list :name "parser" :kind "study" :model_reason "test default" :brief fleet-test-brief :brief_path rel) "k1"))))
      ;; a file outside the fleet directory, or missing: refused, nothing created
      (should (equal "invalid-request" (fleet-rpc-test-err (fleet-rpc-test-req "fleet_task_create" ctok (list :name "parser" :kind "study" :model_reason "test default" :brief_path outside) "k2"))))
      (should (equal "invalid-request" (fleet-rpc-test-err (fleet-rpc-test-req "fleet_task_create" ctok (list :name "parser" :kind "study" :model_reason "test default" :brief_path "commander/briefs/nope.md") "k3"))))
      (should (= 0 (fleet-store-scalar store "SELECT COUNT(*) FROM tasks WHERE fleet_id = ?" fid)))
      (should (= 4 (fleet-store-scalar store "SELECT COUNT(*) FROM events WHERE kind = 'tool-call' AND payload LIKE '%\"outcome\":\"refused\"%'")))
      ;; relative to the fleet directory: the brief is the file's text, copied into the task's revision
      (let* ((r (fleet-rpc-test-req "fleet_task_create" ctok (list :name "parser" :kind "study" :model_reason "test default" :brief_path rel) "k4"))
             (tid (plist-get (plist-get r :result) :task-id)))
        (should tid)
        (should (string-match-p "from file" (fleet-paths-read-file (fleet-core-brief-file store (fleet-store-get store "tasks" tid)))))
        (should (file-exists-p file))
        ;; absolute path under the fleet directory works the same for a retask
        (fleet-test-write file (concat fleet-test-brief "\nsecond scope\n"))
        (let ((r2 (fleet-rpc-test-req "fleet_task_retask" ctok (list :task_id tid :brief_path file) "k5")))
          (should (= 2 (plist-get (plist-get r2 :result) :brief-revision)))
          (should (string-match-p "second scope" (fleet-paths-read-file (fleet-core-brief-file store (fleet-store-get store "tasks" tid))))))
        ;; retask with neither form only changes model/variant (empty scope) and is still accepted
        (should (plist-get (fleet-rpc-test-req "fleet_task_retask" ctok (list :task_id tid :variant "low") "k6") :result))))))

(ert-deftest fleet-rpc-commander-flow-create-start-events-ack ()
  (fleet-rpc-test-with
    (let* ((fid (fleet-core-test-fleet store)) (cid (fleet-sup-test-commander store fid))
           (ctok (fleet-rpc-test-token cid)))
      (fleet-sup-test-settle)
      (let* ((r (fleet-rpc-test-req "fleet_task_create" ctok (list :name "parser" :kind "study" :model_reason "test default" :brief fleet-test-brief) "c1"))
             (tid (plist-get (plist-get r :result) :task-id)))
        (should tid)
        ;; replay with same key and payload returns the same task without creating another
        (should (plist-get (plist-get (fleet-rpc-test-req "fleet_task_create" ctok (list :name "parser" :kind "study" :model_reason "test default" :brief fleet-test-brief) "c1") :result) :replayed))
        (should (= 1 (fleet-store-scalar store "SELECT COUNT(*) FROM tasks WHERE fleet_id = ?" fid)))
        ;; same key, different payload refused
        (should (equal "action-payload-mismatch" (fleet-rpc-test-err (fleet-rpc-test-req "fleet_task_create" ctok (list :name "other" :kind "study" :model_reason "test default" :brief fleet-test-brief) "c1"))))
        ;; start requires idempotency key; returns an operation id; replay returns the same
        (should (equal "invalid-request" (fleet-rpc-test-err (fleet-rpc-test-req "fleet_task_start" ctok (list :task_id tid)))))
        (let* ((s1 (plist-get (fleet-rpc-test-req "fleet_task_start" ctok (list :task_id tid) "s1") :result))
               (s2 (plist-get (fleet-rpc-test-req "fleet_task_start" ctok (list :task_id tid) "s1") :result)))
          (should (plist-get s1 :operation-id))
          (should (equal (plist-get s1 :operation-id) (plist-get s2 :operation-id)))
          (fleet-test-wait-op store (plist-get s1 :operation-id))
          (should (equal "done" (plist-get (plist-get (fleet-rpc-test-req "fleet_operation" ctok (list :operation_id (plist-get s1 :operation-id))) :result) :state)))
          ;; finished actions (the create's recorded result, the done start) leave the default
          ;; started-actions; include_finished brings them back; it must be a boolean
          (let ((ids (lambda (params)
                       (mapcar (lambda (r) (plist-get r :action-id))
                               (append (plist-get (plist-get (fleet-rpc-test-req "fleet_events_pending" ctok params) :result) :started-actions) nil)))))
            (should-not (cl-intersection '("c1" "s1") (funcall ids nil) :test #'equal))
            (should (equal '("c1" "s1") (sort (cl-intersection '("c1" "s1") (funcall ids '(:include_finished t)) :test #'equal) #'string<)))
            (should-not (cl-intersection '("c1" "s1") (funcall ids '(:include_finished :false)) :test #'equal))
            (should (equal "invalid-request" (fleet-rpc-test-err (fleet-rpc-test-req "fleet_events_pending" ctok '(:include_finished "yes")))))))
        ;; operator raises a decision; commander sees it pending, resolves, sends, acks
        (setq fleet-test-fake-turn 'busy)
        (let* ((otok (fleet-rpc-test-token (fleet-core-test-runtime store tid)))
               (st (plist-get (fleet-rpc-test-req "fleet_status" otok '(:phase "needs-decision" :detail "?" :decision (:question "A or B?" :options ["A" "B"] :recommendation "A"))) :result))
               (pending (plist-get (fleet-rpc-test-req "fleet_events_pending" ctok) :result))
               (ev (cl-find-if (lambda (e) (equal (plist-get e :kind) "decision-requested")) (append (plist-get pending :events) nil))))
          (should ev)
          (should (equal (plist-get st :decision-id) (plist-get (plist-get ev :payload) :decision-id)))
          ;; reading twice does not acknowledge
          (should (= 1 (length (append (plist-get (plist-get (fleet-rpc-test-req "fleet_events_pending" ctok) :result) :events) nil))))
          (should (eq t (plist-get (plist-get (fleet-rpc-test-req "fleet_decision_resolve" ctok (list :decision_id (plist-get st :decision-id) :answer "A") "d1") :result) :ok)))
          (let ((m (plist-get (fleet-rpc-test-req "fleet_message_send" ctok (list :task_id tid :text "Answer: A") "m1") :result)))
            (should (member (plist-get m :state) '("queued" "dispatching" "accepted" "turn-observed"))))
          (let ((a (plist-get (fleet-rpc-test-req "fleet_events_ack" ctok (list :event_ids (vector (plist-get ev :event-id)) :disposition "answered A") "k1") :result)))
            (should (= 1 (plist-get a :acknowledged))))
          (should (= 0 (length (cl-remove-if-not (lambda (e) (equal (plist-get e :kind) "decision-requested"))
                                                 (append (plist-get (plist-get (fleet-rpc-test-req "fleet_events_pending" ctok) :result) :events) nil)))))
          ;; snapshot scoped to the fleet
          (let ((snap (plist-get (fleet-rpc-test-req "fleet_snapshot" ctok) :result)))
            (should (= 1 (length (append (plist-get snap :fleets) nil))))
            (should (equal "parser" (plist-get (car (append (plist-get (car (append (plist-get snap :fleets) nil)) :tasks) nil)) :name)))))))))

(ert-deftest fleet-rpc-operator-can-read-its-own-cleanup-evidence ()
  "openclaw 2026-09-10: teardown refused on two untracked __pycache__ files the
operator left behind.  The operator can now run the same check before `done'
(own task only, task_id ignored) and sees the dirty paths; a study task has
no cleanup evidence."
  (fleet-rpc-test-with
    (let* ((repo (fleet-git-test-repo "rpcproj"))
           (fid (fleet-core-test-fleet store "fl")) (cid (fleet-sup-test-commander store fid))
           (change (plist-get (fleet-core-create-task store fid :name "feat" :kind "change" :brief fleet-test-brief :repo repo :delivery "local-ready") :id))
           (study (plist-get (fleet-core-test-study store fid "look") :id)))
      (fleet-sup-test-settle)
      (fleet-core-test-start store change) (fleet-core-test-start store study)
      (let* ((ws (plist-get (fleet-store-get store "tasks" change) :workspace-path))
             (otok (fleet-rpc-test-token (fleet-core-test-runtime store change)))
             (stok (fleet-rpc-test-token (fleet-core-test-runtime store study)))
             (ctok (fleet-rpc-test-token cid)))
        (should (member "fleet_cleanup_evidence"
                        (mapcar (lambda (tl) (plist-get tl :name)) (append (plist-get (plist-get (fleet-rpc-test-req "tools_list" otok) :result) :tools) nil))))
        (fleet-test-write (expand-file-name "pkg/__pycache__/m.cpython-314.pyc" ws) "bytecode")
        ;; the operator's task_id (even another task's) is ignored: own task only
        (let ((r (plist-get (fleet-rpc-test-req "fleet_cleanup_evidence" otok (list :task_id study)) :result)))
          (should (eq t (plist-get r :dirty)))
          (should (equal ["?? pkg/__pycache__/m.cpython-314.pyc"] (plist-get (plist-get r :status) :paths)))
          (should (cl-some (lambda (s) (string-match-p "__pycache__" s)) (append (plist-get (plist-get r :decision) :refusals) nil))))
        ;; a study operator has nothing to inspect; the commander still needs task_id
        (should (equal "invalid-request" (fleet-rpc-test-err (fleet-rpc-test-req "fleet_cleanup_evidence" stok nil))))
        (should (equal "invalid-request" (fleet-rpc-test-err (fleet-rpc-test-req "fleet_cleanup_evidence" ctok nil))))
        (should (eq t (plist-get (plist-get (fleet-rpc-test-req "fleet_cleanup_evidence" ctok (list :task_id change)) :result) :dirty)))
        ;; cleaned up => clean
        (delete-directory (expand-file-name "pkg" ws) t)
        (should-not (plist-get (plist-get (fleet-rpc-test-req "fleet_cleanup_evidence" otok nil) :result) :dirty))
        ;; 2026-09-17: the owner's delivery change travels through fleet_task_delivery, commander only,
        ;; owner_approved required by schema and honoured by core; the operator never sees the tool
        (should-not (member "fleet_task_delivery"
                            (mapcar (lambda (tl) (plist-get tl :name)) (append (plist-get (plist-get (fleet-rpc-test-req "tools_list" otok) :result) :tools) nil))))
        (should (equal "invalid-request" (fleet-rpc-test-err (fleet-rpc-test-req "fleet_task_delivery" ctok (list :task_id change :delivery "integrated") "dl1"))))
        (should (equal "delivery-needs-approval" (fleet-rpc-test-err (fleet-rpc-test-req "fleet_task_delivery" ctok (list :task_id change :delivery "integrated" :owner_approved :false) "dl2"))))
        (should (equal "delivery-needs-remote" (fleet-rpc-test-err (fleet-rpc-test-req "fleet_task_delivery" ctok (list :task_id change :delivery "remote-review" :owner_approved t) "dl3"))))
        (should (equal "invalid-task" (fleet-rpc-test-err (fleet-rpc-test-req "fleet_task_delivery" ctok (list :task_id study :delivery "integrated" :owner_approved t) "dl4"))))
        (let ((r (plist-get (fleet-rpc-test-req "fleet_task_delivery" ctok (list :task_id change :delivery "integrated" :owner_approved t :note "owner: merge locally") "dl5") :result)))
          (should (equal "integrated" (plist-get r :delivery)))
          (should (equal "integrated" (plist-get (fleet-store-get store "tasks" change) :delivery-mode))))))))

(ert-deftest fleet-rpc-retask-failed-task-with-live-runtime-returns-operation ()
  "The commander's fleet_task_retask on a failed task whose operator is idle
returns an operation id (runtime stop first) and later a task-retasked wake."
  (fleet-rpc-test-with
    (let* ((fid (fleet-core-test-fleet store)) (cid (fleet-sup-test-commander store fid))
           (ctok (fleet-rpc-test-token cid)))
      (fleet-sup-test-settle)
      (let* ((tid (plist-get (plist-get (fleet-rpc-test-req "fleet_task_create" ctok (list :name "clone" :kind "ops" :model_reason "test default" :brief fleet-test-brief :resources ["clone-x"]) "c1") :result) :task-id))
             (s1 (plist-get (fleet-rpc-test-req "fleet_task_start" ctok (list :task_id tid) "s1") :result)))
        (fleet-test-wait-op store (plist-get s1 :operation-id))
        (let* ((rt (fleet-core-test-runtime store tid)) (otok (fleet-rpc-test-token rt)))
          (fleet-test-wait-for (lambda () (null (fleet-eca-conn-turn (fleet-eca-conn rt)))) 5)
          (fleet-rpc-test-req "fleet_status" otok '(:phase "failed" :detail "source is not a git root"))
          ;; a replacement for the same resource is refused with the holder
          (let ((r (fleet-rpc-test-req "fleet_task_create" ctok (list :name "clone-2" :kind "ops" :model_reason "test default" :brief fleet-test-brief :resources ["clone-x"]) "c2")))
            (should (equal "resource-claimed" (fleet-rpc-test-err r))))
          ;; a model outside the catalog is refused before anything is stopped
          (should (equal "unknown-model" (fleet-rpc-test-err (fleet-rpc-test-req "fleet_task_retask" ctok (list :task_id tid :brief "" :model "nope/model") "r0"))))
          (should (equal "ready" (plist-get (fleet-store-get store "runtimes" rt) :lifecycle)))
          ;; retask (with a user-requested model/variant) stops the idle runtime as an operation; completion is a wake event
          (let* ((r (plist-get (fleet-rpc-test-req "fleet_task_retask" ctok (list :task_id tid :brief "Corrected scope: use the real repository root." :note "fix" :model "fake/other" :variant "low") "r1") :result)))
            (should (plist-get r :operation-id))
            (should (equal "done" (plist-get (fleet-test-wait-op store (plist-get r :operation-id)) :state))))
          (should (equal "stopped" (plist-get (fleet-store-get store "runtimes" rt) :lifecycle)))
          (should (equal "ready" (plist-get (fleet-store-get store "tasks" tid) :lifecycle)))
          (should (equal "fake/other" (plist-get (fleet-store-get store "tasks" tid) :model)))
          (should (equal "low" (plist-get (fleet-store-get store "tasks" tid) :variant)))
          (should (cl-some (lambda (e) (equal (plist-get e :kind) "task-retasked"))
                           (append (plist-get (plist-get (fleet-rpc-test-req "fleet_events_pending" ctok) :result) :events) nil)))
          ;; and the task starts again on a fresh runtime, on the requested model/variant
          (let ((s2 (plist-get (fleet-rpc-test-req "fleet_task_start" ctok (list :task_id tid) "s2") :result)))
            (should (equal "done" (plist-get (fleet-test-wait-op store (plist-get s2 :operation-id)) :state))))
          (should-not (equal rt (fleet-core-test-runtime store tid)))
          (let ((rt2 (fleet-store-get store "runtimes" (fleet-core-test-runtime store tid))))
            (should (equal "fake/other" (plist-get rt2 :model)))
            (should (equal "low" (plist-get rt2 :variant)))))))))

(ert-deftest fleet-rpc-urgent-message-send-refuses-pending-approval-and-operators ()
  "urgent on the wire: an operator is still refused the tool.  A pending native
approval refuses the whole call with `approval-pending' naming the tool, and
leaves no message row and no stop; once the human has answered, the same call
stops the turn, records the active tool, and its message follows."
  (fleet-rpc-test-with
    (let* ((fid (fleet-core-test-fleet store)) (cid (fleet-sup-test-commander store fid))
           (tid (plist-get (fleet-core-test-study store fid) :id)))
      (fleet-sup-test-settle)
      (fleet-core-test-start store tid)
      (fleet-sup-test-settle)
      (setq fleet-test-fake-turn 'busy)
      (let* ((ctok (fleet-rpc-test-token cid))
             (rid (fleet-core-test-runtime store tid)) (conn (fleet-eca-conn rid))
             (otok (fleet-rpc-test-token rid))
             (messages (lambda () (fleet-store-scalar store "SELECT COUNT(*) FROM messages WHERE target_runtime_id = ?" rid)))
             (interrupts (lambda () (fleet-store-query store "SELECT * FROM events WHERE kind = 'turn-interrupt-requested'")))
             (busy (plist-get (plist-get (fleet-rpc-test-req "fleet_message_send" ctok (list :task_id tid :text "long job") "m1") :result) :message-id)))
        (should (equal busy (plist-get (fleet-eca-conn-turn conn) :message-id)))
        (should (equal "forbidden" (fleet-rpc-test-err (fleet-rpc-test-req "fleet_message_send" otok (list :task_id tid :text "x" :urgent t) "o1"))))
        (setf (fleet-eca-conn-pending-approvals conn) '("call_1")
              (fleet-eca-conn-active-tools conn) (list (list "call_1" :name "shell_command" :phase 'approval)))
        (let ((n (funcall messages))
              (err (plist-get (fleet-rpc-test-req "fleet_message_send" ctok (list :task_id tid :text "stop" :urgent t) "m2") :error)))
          (should (equal "approval-pending" (plist-get err :code)))
          (should (equal ["shell_command"] (plist-get (plist-get err :evidence) :tools)))
          (should (= n (funcall messages))))
        (fleet-sup-test-settle)
        (should (equal busy (plist-get (fleet-eca-conn-turn conn) :message-id)))
        (should-not (funcall interrupts))
        ;; the human answered the approval: the same call now interrupts
        (setf (fleet-eca-conn-pending-approvals conn) nil)
        (let ((m (plist-get (plist-get (fleet-rpc-test-req "fleet_message_send" ctok (list :task_id tid :text "stop" :urgent t) "m2") :result) :message-id)))
          (should m)
          (should (= 1 (length (funcall interrupts))))
          (should (equal "shell_command" (plist-get (fleet-store-unjson (plist-get (car (funcall interrupts)) :payload)) :active-tool)))
          (should (fleet-test-wait-for (lambda () (equal m (plist-get (fleet-eca-conn-turn conn) :message-id))) 5)))))))

(provide 'fleet-rpc-tests)
;;; fleet-rpc-tests.el ends here
