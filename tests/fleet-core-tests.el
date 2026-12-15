;;; fleet-core-tests.el --- Tests for fleet-core -*- lexical-binding: t; -*-
;;; Code:

(require 'ert)
(require 'fleet-core)
(require 'fleet-test-fakes)
(require 'fleet-git-tests) ; git fixture helpers

(defun fleet-core-test-fleet (store &optional name)
  "Create a fleet and return its id."
  (plist-get (fleet-core-create-fleet store (or name "f")) :id))

(defun fleet-core-test-study (store fid &optional name)
  "Create a study task; return its row."
  (fleet-core-create-task store fid :name (or name "study1") :kind "study" :brief fleet-test-brief))

(defun fleet-core-test-start (store tid)
  "Start TID and wait for the operation; return the op row.
The fixture operator writes a `report.md' in the task directory at start, so
tests can register it as a deliverable (registration requires the path to
exist)."
  (let ((r (fleet-core-start-task store tid)))
    (prog1 (fleet-test-wait-op store (plist-get r :operation-id))
      (let ((task (fleet-store-get store "tasks" tid)))
        (fleet-test-write (expand-file-name "report.md" (fleet-core-task-dir store task)) "# Report\nfixture\n")))))

(defun fleet-core-test-runtime (store tid)
  "Current runtime id of task TID."
  (plist-get (fleet-store-get store "tasks" tid) :current-runtime-id))

(defun fleet-core-test-simulate-process-death (conn)
  "Deliver a dead-process sentinel to CONN without launching a subprocess."
  (let ((proc 'fleet-core-test-dead-process) sentinel)
    (setf (fleet-eca-conn-process conn) proc)
    (cl-letf (((symbol-function 'process-live-p) (lambda (_process) nil))
              ((symbol-function 'process-sentinel) (lambda (_process) nil))
              ((symbol-function 'set-process-sentinel) (lambda (_process function) (setq sentinel function)))
              ((symbol-function 'process-exit-status) (lambda (_process) 255)))
      (fleet-eca--wrap-sentinel conn)
      (funcall sentinel proc "exited abnormally\n"))))

(ert-deftest fleet-core-create-fleet-and-task ()
  (fleet-test-with-fakes
    (let* ((fid (fleet-core-test-fleet store "compiler"))
           (fleet (fleet-store-get store "fleets" fid)))
      (should (equal (plist-get fleet :lifecycle) "active"))
      (should (file-exists-p (expand-file-name "about.md" (plist-get fleet :artifact-root))))
      (should (file-exists-p (expand-file-name "commander/context.md" (plist-get fleet :artifact-root))))
      (fleet-test-should-fail 'fleet-exists (fleet-core-create-fleet store "compiler"))
      (fleet-test-should-fail 'invalid-name (fleet-core-create-fleet store "bad name"))
      (let ((task (fleet-core-test-study store fid "parser")))
        (should (equal (plist-get task :lifecycle) "ready"))
        (should (= 1 (plist-get task :brief-revision)))
        (should (fleet-core-brief-runnable-p store task))
        (should (file-exists-p (expand-file-name "briefs/0001.md" (fleet-core-task-dir store task))))
        (should (file-exists-p (expand-file-name "brief.md" (fleet-core-task-dir store task))))
        (should (string-match-p "revision 1" (fleet-paths-read-file (fleet-core-brief-file store task))))
        (fleet-test-should-fail 'task-exists (fleet-core-test-study store fid "parser"))
        (fleet-test-should-fail 'invalid-task (fleet-core-create-task store fid :name "x" :kind "study" :brief "too short"))
        (fleet-test-should-fail 'invalid-task (fleet-core-create-task store fid :name "x" :kind "weird" :brief fleet-test-brief))
        (fleet-test-should-fail 'invalid-task (fleet-core-create-task store fid :name "x" :kind "change" :brief fleet-test-brief :repo "/nonexistent"))))))

(ert-deftest fleet-core-delivery-follows-the-repository-and-refuses-impossible-review ()
  "Live run 2026-09-17: a commander whose create call lost `delivery' got the
fixed default remote-review on a repository with no remote; teardown refused
the contract only after the work was done.  Judge it at creation instead."
  (fleet-test-with-fakes
    (let* ((local (fleet-git-test-repo "local-only"))
           (hosted (fleet-git-test-repo "hosted"))
           (bare (expand-file-name "hosted.git" fleet-development-root))
           (fid (fleet-core-test-fleet store "fl")))
      (fleet-git-test-git hosted "init" "-q" "--bare" bare)
      (fleet-git-test-git hosted "remote" "add" "origin" bare)
      ;; no remote: omitted delivery follows the repository
      (let ((task (fleet-core-create-task store fid :name "a" :kind "change" :brief fleet-test-brief :repo local)))
        (should (equal "local-ready" (plist-get task :delivery-mode)))
        (should (equal "default-no-remote" (plist-get task :delivery-source)))
        (let ((ev (fleet-store-query1 store "SELECT payload FROM events WHERE task_id = ? AND kind = 'task-created'" (plist-get task :id))))
          (should (equal "local-ready" (plist-get (fleet-store-unjson (plist-get ev :payload)) :delivery)))
          (should (equal "default-no-remote" (plist-get (fleet-store-unjson (plist-get ev :payload)) :delivery-source)))))
      ;; no remote: an explicit promise to push is refused now, not at teardown
      (fleet-test-should-fail 'delivery-needs-remote
                              (fleet-core-create-task store fid :name "b" :kind "change" :brief fleet-test-brief :repo local :delivery "remote-review"))
      (should (equal "integrated"
                     (plist-get (fleet-core-create-task store fid :name "c" :kind "change" :brief fleet-test-brief :repo local :delivery "integrated") :delivery-mode)))
      ;; with a remote: the review default and the explicit choice both stand
      (let ((task (fleet-core-create-task store fid :name "d" :kind "change" :brief fleet-test-brief :repo hosted)))
        (should (equal "remote-review" (plist-get task :delivery-mode)))
        (should (equal "default" (plist-get task :delivery-source))))
      (should (equal "explicit"
                     (plist-get (fleet-core-create-task store fid :name "e" :kind "change" :brief fleet-test-brief :repo hosted :delivery "remote-review") :delivery-source)))
      ;; studies carry no delivery contract at all
      (let ((study (fleet-core-create-task store fid :name "s" :kind "study" :brief fleet-test-brief :repo local)))
        (should-not (plist-get study :delivery-mode))
        (should-not (plist-get study :delivery-source))))))

(ert-deftest fleet-core-open-failed-operations-drop-superseded-failures ()
  "Live run 2026-09-17: a teardown refused on evidence, retried successfully
after a merge, kept showing in doctor after the fleet was destroyed.  History
keeps the row; attention does not."
  (fleet-test-with-fakes
    (let* ((fid (fleet-core-test-fleet store "fl"))
           (t1 (plist-get (fleet-core-test-study store fid "one") :id))
           (t2 (plist-get (fleet-core-test-study store fid "two") :id))
           (ids (lambda () (mapcar (lambda (o) (plist-get o :id)) (fleet-core-open-failed-operations store))))
           (fail (lambda (kind tid)
                   (let ((op (fleet-core-operation-begin store kind :fleet-id fid :task-id tid)))
                     (fleet-core-operation-finish store op :state "failed" :error "nope")
                     ;; created_at has millisecond resolution; keep later ops strictly later
                     (sleep-for 0.01)
                     op))))
      (let ((a (funcall fail "task-teardown" t1))
            (b (funcall fail "task-teardown" t2))
            (c (funcall fail "runtime-stop" t2)))
        (should (equal (sort (copy-sequence (list a b c)) #'string<) (sort (funcall ids) #'string<)))
        ;; a later teardown of t1 succeeds: its failure is history
        (let ((ok (fleet-core-operation-begin store "task-teardown" :fleet-id fid :task-id t1)))
          (fleet-core-operation-finish store ok :state "done"))
        (should (equal (sort (copy-sequence (list b c)) #'string<) (sort (funcall ids) #'string<)))
        ;; a later *different* kind on t2 does not settle its teardown failure
        (let ((ok (fleet-core-operation-begin store "brief-publish" :fleet-id fid :task-id t2)))
          (fleet-core-operation-finish store ok :state "done"))
        (should (member b (funcall ids)))
        ;; archiving t2 settles everything about it
        (fleet-store-transaction store
          (fleet-store-update store "tasks" t2 (fleet-store-touch (list :lifecycle "archived"))))
        (should-not (funcall ids))
        ;; a fleet-level failure with no task is settled by archiving the fleet
        (let ((d (fleet-core-operation-begin store "fleet-retire" :fleet-id fid)))
          (fleet-core-operation-finish store d :state "failed" :error "rename")
          (should (equal (list d) (funcall ids)))
          (fleet-store-transaction store
            (fleet-store-update store "fleets" fid (fleet-store-touch (list :lifecycle "archived"))))
          (should-not (funcall ids))
          ;; every failure is still in the journal
          (should (= 4 (fleet-store-scalar store "SELECT COUNT(*) FROM operations WHERE state = 'failed'"))))))))

(ert-deftest fleet-core-eca-overlay-disables-ask-user-for-operators-only ()
  "Operators and lieutenants lose ask_user (their question channels are
needs-decision and fleet_report); the commander keeps it."
  (let* ((parse (lambda (role) (fleet-store-unjson (fleet-core--role-config-overlay role))))
         (commander (funcall parse "commander"))
         (lieutenant (funcall parse "lieutenant"))
         (operator (funcall parse "operator")))
    (should (equal (append (plist-get commander :disabledTools) nil) '("eca__spawn_agent")))
    (should (equal (append (plist-get lieutenant :disabledTools) nil) '("eca__spawn_agent" "eca__ask_user")))
    (should (equal (append (plist-get operator :disabledTools) nil) '("eca__spawn_agent" "eca__ask_user")))
    ;; All roles still get the MCP bridge entry.
    (dolist (o (list commander lieutenant operator))
      (should (equal (plist-get (plist-get (plist-get o :mcpServers) :fleet) :command) fleet-python-executable)))))

(ert-deftest fleet-core-eca-overlay-sets-context-settings-per-role ()
  "Supervisors (commander, lieutenant) get autoCompactPercentage 20 and the
1-hour Anthropic cache; operators get 40 and no cacheRetention key; a nil
defcustom omits its key so ECA's default (or the owner's config) applies."
  (let ((parse (lambda (role) (fleet-store-unjson (fleet-core--role-config-overlay role)))))
    (let ((fleet-supervisor-auto-compact-percentage 20)
          (fleet-operator-auto-compact-percentage 40)
          (fleet-supervisor-cache-retention "long"))
      (dolist (role '("commander" "lieutenant"))
        (let ((o (funcall parse role)))
          (should (eql 20 (plist-get o :autoCompactPercentage)))
          (should (equal "long" (plist-get (plist-get (plist-get o :providers) :anthropic) :cacheRetention)))))
      (let ((o (funcall parse "operator")))
        (should (eql 40 (plist-get o :autoCompactPercentage)))
        (should-not (plist-member o :providers)))
      ;; The JSON text itself: nested object, not a flattened key.
      (should (string-match-p "\"providers\":{\"anthropic\":{\"cacheRetention\":\"long\"}}"
                              (fleet-core--role-config-overlay "commander"))))
    (let ((fleet-supervisor-auto-compact-percentage nil)
          (fleet-operator-auto-compact-percentage nil)
          (fleet-supervisor-cache-retention nil))
      (dolist (role '("commander" "lieutenant" "operator"))
        (let ((o (funcall parse role)))
          (should-not (plist-member o :autoCompactPercentage))
          (should-not (plist-member o :providers))
          ;; The rest of the overlay is unchanged.
          (should (plist-get o :mcpServers))
          (should (plist-get o :disabledTools)))))))

(ert-deftest fleet-core-lieutenant-is-a-child-fleet-with-selector-and-effective-role ()
  "A lieutenant is created under a root with a charter, resolves as root/child,
cannot nest, needs a charter, and its commander runtime acts as a lieutenant."
  (fleet-test-with-fakes
    (let* ((root-id (fleet-core-test-fleet store "workshop"))
           (lt (fleet-core-create-fleet store "frontend" :parent-id root-id :charter "UI work"))
           (lt-id (plist-get lt :id)))
      (should (equal (plist-get lt :parent-id) root-id))
      (should (equal (plist-get lt :charter) "UI work"))
      (should (equal (fleet-core-fleet-selector store lt) "workshop/frontend"))
      (should (equal (plist-get (fleet-core-fleet store "workshop/frontend") :id) lt-id))
      (should (equal (plist-get (fleet-core-fleet store "workshop") :id) root-id))
      (fleet-test-should-fail 'no-such-fleet (fleet-core-fleet store "frontend"))
      (fleet-test-should-fail 'no-such-fleet (fleet-core-fleet store "workshop/backend"))
      ;; Same name under another root is fine; a sibling clash and nesting are not.
      (let ((other (fleet-core-test-fleet store "other")))
        (should (fleet-core-create-fleet store "frontend" :parent-id other :charter "UI elsewhere")))
      (fleet-test-should-fail 'fleet-exists (fleet-core-create-fleet store "frontend" :parent-id root-id :charter "again"))
      (fleet-test-should-fail 'nested-lieutenant (fleet-core-create-fleet store "deeper" :parent-id lt-id :charter "no"))
      (fleet-test-should-fail 'charter-required (fleet-core-create-fleet store "mute" :parent-id root-id))
      (should (equal (mapcar (lambda (f) (plist-get f :name)) (fleet-core-lieutenants store root-id)) '("frontend")))
      (should (equal (plist-get (fleet-core-root-fleet store lt) :id) root-id))
      ;; Effective role: the lieutenant's commander runtime is a lieutenant; the root's is a commander.
      (let ((rt-root (fleet-core--new-runtime store :role "commander" :fleet-id root-id))
            (rt-lt (fleet-core--new-runtime store :role "commander" :fleet-id lt-id)))
        (should (equal (fleet-core-effective-role store rt-root) "commander"))
        (should (equal (fleet-core-effective-role store rt-lt) "lieutenant"))
        (should (equal (fleet-core-runtime-display-name store rt-lt) "*eca:lieutenant:workshop/frontend*"))))))

(ert-deftest fleet-core-model-and-variant-flow-to-runtimes-and-unknown-models-are-refused ()
  (fleet-test-with-fakes
    ;; Nothing announced yet: any id passes through (ECA judges it later).
    (let* ((fid (plist-get (fleet-core-create-fleet store "m" :model "whatever/x" :variant "high") :id))
           (fleet (fleet-store-get store "fleets" fid)))
      (should (equal (plist-get fleet :commander-model) "whatever/x"))
      (should (equal (plist-get fleet :commander-variant) "high"))
      ;; Catalog known (the fake announces it at every start): refusal with suggestions.
      (fleet-store-record-eca-catalog store :models '("fake/model" "fake/other" "openai/gpt-5.6-terra") :default-model "fake/model")
      (let ((err (fleet-test-should-fail 'unknown-model
                   (fleet-core-create-task store fid :name "bad" :kind "study" :brief fleet-test-brief :model "gpt 5.6 terra"))))
        (should (equal (plist-get (fleet-error-evidence err) :suggestions) '("openai/gpt-5.6-terra"))))
      ;; Explicit task model/variant reach the runtime; a task without them records the effective default.
      (let* ((task (fleet-core-create-task store fid :name "picky" :kind "study" :brief fleet-test-brief :model "fake/other" :variant "low"))
             (plain (fleet-core-test-study store fid "plain")))
        (should (equal (plist-get task :variant) "low"))
        (fleet-core-test-start store (plist-get task :id))
        (fleet-core-test-start store (plist-get plain :id))
        (let ((rt (fleet-store-get store "runtimes" (fleet-core-test-runtime store (plist-get task :id))))
              (rt2 (fleet-store-get store "runtimes" (fleet-core-test-runtime store (plist-get plain :id)))))
          (should (equal (plist-get rt :model) "fake/other"))
          (should (equal (plist-get rt :variant) "low"))
          (should (equal (plist-get rt2 :model) "fake/model"))
          (should-not (plist-get rt2 :variant)))))))

(defconst fleet-core-test-policy-json
  "{\"default\": {\"model\": \"fake/model\"},
    \"ask_first\": [\"fake/pricey\"],
    \"fallback\": {\"fake/model\": \"fake/other\"},
    \"rules\": [
      {\"when\": \"ambiguous feature work\", \"use\": [{\"model\": \"fake/pricey\", \"variant\": \"high\"}, \"fake/other\"], \"why\": \"standing rule\"},
      {\"when\": \"simple chore\", \"use\": \"fake/other\"}]}")

(ert-deftest fleet-core-operator-model-follows-owner-policy-and-ask-first-gate ()
  "The commander routes under the owner's rules and states a reason; Fleet
supplies the default, validates against the catalog, records the choice, and
refuses ask-first models (or everything, under the wildcard) until the
commander asserts the user's approval, however they were chosen."
  (fleet-test-with-fakes
    (let* ((fid (fleet-core-test-fleet store "pol"))
           (fleet-operator-model nil) (fleet-operator-variant nil)
           (mk (lambda (name &rest more)
                 (apply #'fleet-core-create-task store fid :name name :kind "study" :brief fleet-test-brief more)))
           (created (lambda (task) (fleet-store-unjson (plist-get (fleet-store-query1 store "SELECT payload FROM events WHERE task_id = ? AND kind = 'task-created'" (plist-get task :id)) :payload)))))
      ;; No policy file: the ECA default as before, and the audit trail says so.
      (let ((task (funcall mk "plain" :model-reason "no policy, default")))
        (should-not (plist-get task :model))
        (should (equal (plist-get task :model-source) "eca-default"))
        (should (equal (plist-get (funcall created task) :model-source) "eca-default"))
        (should (equal (plist-get (funcall created task) :model-reason) "no policy, default")))
      (let ((fleet-operator-model "fake/other"))
        (should (equal (plist-get (funcall mk "cfg") :model-source) "config")))
      ;; A malformed policy refuses creation rather than silently using defaults.
      (fleet-test-write-config :models "{\"rules\": 3}")
      (fleet-test-should-fail 'invalid-model-policy (funcall mk "broken"))
      (should (string-match-p "could not be loaded" (fleet-core--models-section store '(:id "none"))))
      (fleet-test-write-config :models fleet-core-test-policy-json)
      ;; The commander applied rule 1: the model is ask-first, so creation is refused with the reason echoed.
      (let ((err (fleet-test-should-fail 'model-needs-approval
                   (funcall mk "ask" :model "fake/pricey" :variant "high" :model-reason "rule 1: ambiguous feature work"))))
        (should (equal (plist-get (fleet-error-evidence err) :model) "fake/pricey"))
        (should (equal (plist-get (fleet-error-evidence err) :variant) "high"))
        (should (equal (plist-get (fleet-error-evidence err) :source) "explicit"))
        (should (equal (plist-get (fleet-error-evidence err) :reason) "rule 1: ambiguous feature work")))
      (should-not (fleet-store-task-by-name store fid "ask"))
      (let ((task (funcall mk "ask" :model "fake/pricey" :variant "high" :model-reason "rule 1" :owner-approved t)))
        (should (equal (plist-get task :model) "fake/pricey"))
        (should (equal (plist-get task :variant) "high"))
        (should (equal (plist-get task :model-source) "explicit"))
        (should (eq t (plist-get (funcall created task) :owner-approved)))
        (should (equal (plist-get (funcall created task) :model-reason) "rule 1")))
      ;; No rule applies: omit model, get the policy default, no approval, no variant unless asked.
      (let ((task (funcall mk "easy" :model-reason "no rule applies")))
        (should (equal (plist-get task :model) "fake/model"))
        (should-not (plist-get task :variant))
        (should (equal (plist-get task :model-source) "policy-default")))
      (should (equal (plist-get (funcall mk "easy-low" :variant "low") :variant) "low"))
      ;; A non-ask-first rule model needs no approval.
      (should (equal (plist-get (funcall mk "chore" :model "fake/other" :model-reason "rule 2") :model) "fake/other"))
      ;; Catalog known: models the catalog lacks are refused even when approved; the default falls through when absent.
      (fleet-store-record-eca-catalog store :models '("fake/model" "fake/other") :default-model "fake/model")
      (fleet-test-should-fail 'unknown-model (funcall mk "gone" :model "fake/pricey" :owner-approved t))
      (fleet-store-record-eca-catalog store :models '("fake/other" "fake/pricey"))
      (let ((fleet-operator-model "fake/other"))
        (should (equal (plist-get (funcall mk "nodefault") :model-source) "config")))
      (fleet-store-record-eca-catalog store :models '("fake/model" "fake/other" "fake/pricey"))
      ;; Retask: "default" returns to the policy default; an explicit ask-first model needs approval too.
      (let* ((tid (plist-get (fleet-store-task-by-name store fid "chore") :id)))
        (should (equal (plist-get (fleet-core-retask store tid "" :model "default" :variant "default") :model) "fake/model"))
        (fleet-test-should-fail 'model-needs-approval (fleet-core-retask store tid "" :model "fake/pricey"))
        (should (equal (plist-get (fleet-core-retask store tid "" :model "fake/pricey" :owner-approved t) :model) "fake/pricey")))
      ;; The commander's boot message explains the policy it works under.
      (let ((boot (fleet-core--models-section store '(:id "none"))))
        (should (string-match-p "Operator default: `fake/model`" boot))
        (should (string-match-p "### Operator model policy" boot))
        (should (string-match-p "Ask first.*`fake/pricey`" boot))
        (should-not (string-match-p "does not offer" boot)))
      (fleet-store-record-eca-catalog store :models '("fake/model" "fake/other"))
      (should (string-match-p "does not offer.*`fake/pricey`" (fleet-core--models-section store '(:id "none"))))
      ;; Wildcard: while the owner is shaping the rules, everything asks first — the default included.
      (fleet-test-write-config :models "{\"default\": \"fake/model\", \"ask_first\": [\"*\"]}")
      (fleet-test-should-fail 'model-needs-approval (funcall mk "wild" :model-reason "default"))
      (fleet-test-should-fail 'model-needs-approval (funcall mk "wild" :model "fake/other" :model-reason "user named it"))
      (should (equal (plist-get (funcall mk "wild" :model-reason "default, user agreed" :owner-approved t) :model) "fake/model"))
      (delete-file (fleet-config-file))
      (should (string-match-p "No owner policy file" (fleet-core--models-section store '(:id "none")))))))

(ert-deftest fleet-core-commander-model-pin-is-changeable-and-governs-the-next-start ()
  "A fleet created without a model can be pinned later; the pin (else the
defcustom, else the ECA default) is what each commander start launches with."
  (fleet-test-with-fakes
    (let* ((fid (fleet-core-test-fleet store "pin"))
           (commander-rt (lambda () (fleet-store-get store "runtimes" (plist-get (fleet-store-get store "fleets" fid) :commander-runtime-id))))
           (start (lambda ()
                    (fleet-test-wait-op store (fleet-core-start-commander store fid))
                    (let (done)
                      (fleet-core-stop-commander store fid :callback (lambda (_) (setq done t)))
                      (fleet-test-wait-for (lambda () done) 10)))))
      (should-not (plist-get (fleet-store-get store "fleets" fid) :commander-model))
      ;; No pin, no defcustom: the runtime records the announced default.
      (let ((fleet-commander-model nil) (fleet-commander-variant nil))
        (should (equal (fleet-core-commander-model (fleet-store-get store "fleets" fid)) (cons nil nil)))
        (funcall start)
        (should (equal (plist-get (funcall commander-rt) :model) "fake/model")))
      ;; No pin, no defcustom: the policy `default' is for operators only, so
      ;; the commander still follows the ECA default; the policy's own
      ;; `commander' selection is what governs it.
      (let ((fleet-commander-model nil) (fleet-commander-variant nil))
        (fleet-test-write-config :models "{\"default\": {\"model\": \"fake/other\", \"variant\": \"low\"}}")
        (should (equal (fleet-core-commander-model (fleet-store-get store "fleets" fid)) (cons nil nil)))
        (fleet-test-write-config :models "{\"default\": \"fake/model\", \"commander\": {\"model\": \"fake/other\", \"variant\": \"low\"}, \"lieutenant\": \"fake/model\"}")
        (should (equal (fleet-core-commander-model (fleet-store-get store "fleets" fid)) (cons "fake/other" "low")))
        (funcall start)
        (should (equal (plist-get (funcall commander-rt) :model) "fake/other"))
        (should (equal (plist-get (funcall commander-rt) :variant) "low"))
        ;; a variant defcustom alone overrides only the variant
        (let ((fleet-commander-variant "high"))
          (should (equal (fleet-core-commander-model (fleet-store-get store "fleets" fid)) (cons "fake/other" "high"))))
        ;; a fleet with a parent reads the lieutenant selection instead
        (should (equal (fleet-core-commander-model (list :parent-id "some-root")) (cons "fake/model" nil)))
        (delete-file (fleet-config-file)))
      ;; No pin: the defcustoms now apply to an existing fleet too (previously only at creation).
      (let ((fleet-commander-model "fake/other") (fleet-commander-variant "low"))
        (funcall start)
        (should (equal (plist-get (funcall commander-rt) :model) "fake/other"))
        (should (equal (plist-get (funcall commander-rt) :variant) "low")))
      ;; Pin: validated against the known catalog, persisted, evented, and it beats the defcustom.
      (fleet-store-record-eca-catalog store :models '("fake/model" "fake/other") :default-model "fake/model")
      (let ((err (fleet-test-should-fail 'unknown-model (fleet-core-set-commander-model store fid :model "the Other one"))))
        (should (equal (plist-get (fleet-error-evidence err) :suggestions) '("fake/other"))))
      (should-not (plist-get (fleet-store-get store "fleets" fid) :commander-model))
      (let ((fleet (fleet-core-set-commander-model store fid :model "fake/model" :variant "high")))
        (should (equal (plist-get fleet :commander-model) "fake/model"))
        (should (equal (plist-get fleet :commander-variant) "high"))
        (let ((fleet-commander-model "fake/other") (fleet-commander-variant "low"))
          (should (equal (fleet-core-commander-model fleet) (cons "fake/model" "high")))
          (funcall start)
          (should (equal (plist-get (funcall commander-rt) :model) "fake/model"))
          (should (equal (plist-get (funcall commander-rt) :variant) "high"))))
      (let ((ev (fleet-store-unjson (fleet-store-scalar store "SELECT payload FROM events WHERE fleet_id = ? AND kind = 'commander-model-changed' ORDER BY seq DESC LIMIT 1" fid))))
        (should (equal (plist-get ev :model) "fake/model"))
        (should-not (plist-get ev :previous-model)))
      ;; Clearing the pin falls back again; the live commander is never touched by a pin change.
      (fleet-core-set-commander-model store fid :model nil :variant nil)
      (should-not (plist-get (fleet-store-get store "fleets" fid) :commander-model))
      (fleet-test-wait-op store (fleet-core-start-commander store fid))
      (fleet-core-set-commander-model store fid :model "fake/other")
      (should (equal (plist-get (funcall commander-rt) :model) "fake/model"))
      (should (equal (plist-get (funcall commander-rt) :lifecycle) "ready")))))

(ert-deftest fleet-core-configured-lieutenants-are-created-updated-and-never-removed ()
  "ensure-lieutenants creates configured lieutenants (pin from the entry, else
the root's), records charter/pin changes, reports lieutenants no longer in the
file without touching them, and refuses on a lieutenant."
  (fleet-test-with-fakes
    (let* ((fleet-commander-model nil) (fleet-commander-variant nil)
           (root (fleet-core-create-fleet store "workshop" :model "fake/model" :variant "high"))
           (rid (plist-get root :id))
           (by-name (lambda (n) (fleet-store-fleet-by-name store n rid))))
      ;; No config: nothing to do, nothing created.
      (should (equal (fleet-core-ensure-lieutenants store rid) '(:created nil :updated nil :unconfigured nil)))
      (fleet-test-write-config
       :fleets "{\"workshop\": {\"lieutenants\": {\"frontend\": {\"charter\": \"UI\"}, \"backend\": {\"charter\": \"data\", \"model\": \"fake/other\"}}}}")
      (let ((r (fleet-core-ensure-lieutenants store rid)))
        (should (equal (mapcar (lambda (f) (plist-get f :name)) (plist-get r :created)) '("frontend" "backend")))
        (should-not (plist-get r :updated)))
      (should (equal (plist-get (funcall by-name "frontend") :commander-model) "fake/model"))
      (should (equal (plist-get (funcall by-name "frontend") :commander-variant) "high"))
      (should (equal (plist-get (funcall by-name "backend") :commander-model) "fake/other"))
      (should-not (plist-get (funcall by-name "backend") :commander-variant))
      (should (file-exists-p (expand-file-name "commander/context.md" (plist-get (funcall by-name "frontend") :artifact-root))))
      ;; Idempotent.
      (should (equal (fleet-core-ensure-lieutenants store rid) '(:created nil :updated nil :unconfigured nil)))
      ;; Charter edit is recorded; a dropped entry is reported, not removed.
      (fleet-test-write-config :fleets "{\"workshop\": {\"lieutenants\": {\"frontend\": {\"charter\": \"UI and a11y\"}}}}")
      (let ((r (fleet-core-ensure-lieutenants store rid)))
        (should (equal (mapcar (lambda (f) (plist-get f :name)) (plist-get r :updated)) '("frontend")))
        (should (equal (mapcar (lambda (f) (plist-get f :name)) (plist-get r :unconfigured)) '("backend"))))
      (should (equal (plist-get (funcall by-name "frontend") :charter) "UI and a11y"))
      (should (funcall by-name "backend"))
      (should (= 2 (length (fleet-core-lieutenants store rid))))
      ;; The owner's `lieutenant' selection beats the root's pin for entries
      ;; without a model of their own; an entry model still wins.
      (fleet-test-write-config :models "{\"lieutenant\": {\"model\": \"fake/other\", \"variant\": \"low\"}}"
                               :fleets "{\"workshop\": {\"lieutenants\": {\"frontend\": {\"charter\": \"UI and a11y\"}, \"backend\": {\"charter\": \"data\", \"model\": \"fake/model\"}}}}")
      (let ((r (fleet-core-ensure-lieutenants store rid)))
        (should (equal (sort (mapcar (lambda (f) (plist-get f :name)) (plist-get r :updated)) #'string<) '("backend" "frontend"))))
      (should (equal (plist-get (funcall by-name "frontend") :commander-model) "fake/other"))
      (should (equal (plist-get (funcall by-name "frontend") :commander-variant) "low"))
      (should (equal (plist-get (funcall by-name "backend") :commander-model) "fake/model"))
      ;; An unpinned root and no lieutenant selection leave the lieutenant
      ;; unpinned too: its start follows the ECA default rather than freezing
      ;; today's default into a pin.
      (let ((bare (fleet-core-create-fleet store "bare")))
        (fleet-test-write-config :fleets "{\"bare\": {\"lieutenants\": {\"a\": {\"charter\": \"x\"}}}}")
        (fleet-core-ensure-lieutenants store (plist-get bare :id))
        (let ((a (fleet-store-fleet-by-name store "a" (plist-get bare :id))))
          (should-not (plist-get a :commander-model))
          (should (equal (fleet-core-commander-model a) (cons nil nil)))))
      ;; Malformed section: refused with the reason, nothing changed.
      (fleet-test-write-config :fleets "{\"workshop\": {\"lieutenants\": {\"x\": {}}}}")
      (fleet-test-should-fail 'invalid-fleet-config (fleet-core-ensure-lieutenants store rid))
      (should (= 2 (length (fleet-core-lieutenants store rid))))
      (fleet-test-should-fail 'nested-lieutenant (fleet-core-ensure-lieutenants store (plist-get (funcall by-name "frontend") :id))))))

(ert-deftest fleet-core-lieutenant-boot-carries-charter-and-root-boot-lists-lieutenants ()
  "A lieutenant boots as a commander of its own fleet plus the lieutenant
overlay and charter; the root's boot lists its lieutenants and charters."
  (fleet-test-with-fakes
    (let* ((rid (fleet-core-test-fleet store "workshop"))
           (lt (fleet-core-create-fleet store "frontend" :parent-id rid :charter "UI and browser-facing work"))
           (lid (plist-get lt :id)))
      (fleet-test-wait-op store (fleet-core-start-commander store lid))
      (let* ((lt (fleet-store-get store "fleets" lid))
             (rt (fleet-store-get store "runtimes" (plist-get lt :commander-runtime-id)))
             (boot (plist-get (car (last fleet-test-fake-submissions)) :text)))
        (should (equal (plist-get rt :lifecycle) "ready"))
        (should (equal (plist-get rt :role) "commander"))
        (should (equal (fleet-core-effective-role store rt) "lieutenant"))
        (should (equal (fleet-eca-conn-display-name (fleet-eca-conn (plist-get rt :id))) "*eca:lieutenant:workshop/frontend*"))
        (should (string-match-p "# You are a lieutenant" boot))
        (should (string-match-p "## Your charter\nUI and browser-facing work" boot))
        (should (string-match-p (format "lieutenant `frontend` of fleet `workshop` (id `%s`)" rid) boot))
        (should (string-match-p "Fleet: `workshop/frontend`" boot))
        ;; The doctrine's Lieutenants section is shared; the listing of lieutenants is the root's alone.
        (should-not (string-match-p "(fleet id `" boot)))
      (fleet-test-wait-op store (fleet-core-start-commander store rid))
      (let ((boot (plist-get (car fleet-test-fake-submissions) :text)))
        (should (string-match-p "## Lieutenants" boot))
        (should (string-match-p (format "- `frontend` (fleet id `%s`): UI and browser-facing work\n  runtime ready · 0 open request(s)" lid) boot))
        (should (string-match-p "fleet_delegate" boot))
        (should-not (string-match-p "# You are a lieutenant" boot))))))

(defun fleet-core-test-occurrences (needle text)
  "Number of occurrences of literal NEEDLE in TEXT."
  (let ((n 0) (start 0))
    (while (string-match (regexp-quote needle) text start)
      (setq n (1+ n) start (match-end 0)))
    n))

(defconst fleet-core-test-context-warning "## Warning: your handoff note is oversized"
  "Marker of the oversized-handoff warning in a commander boot payload.")

(ert-deftest fleet-core-oversized-context-warns-once-on-bytes-and-never-blocks ()
  "`commander/context.md' is boot-loaded whole, so an oversized one is paid at
every boot and every replacement.  The threshold is strict (nothing at exactly
65536 bytes), measured in bytes rather than decoded characters, the warning is
composed exactly once, and boot is never refused."
  (fleet-test-with-fakes
    (let* ((fleet (fleet-core-create-fleet store "handoff"))
           (root (plist-get fleet :artifact-root))
           (ctx (expand-file-name "commander/context.md" root))
           (rt '(:id "rt-unlaunched"))
           (payload (lambda (&optional recovery) (fleet-core-commander-boot-payload store fleet rt recovery))))
      ;; Exactly at the threshold: no warning, and none below it either.
      (fleet-paths-write-atomically ctx (make-string fleet-core-context-warn-bytes ?x))
      (should (= fleet-core-context-warn-bytes (file-attribute-size (file-attributes ctx))))
      (should-not (fleet-core-context-oversize-bytes root))
      (should-not (fleet-core--context-warning root))
      (should (= 0 (fleet-core-test-occurrences fleet-core-test-context-warning (funcall payload))))
      (fleet-paths-write-atomically ctx (make-string 10 ?x))
      (should-not (fleet-core-context-oversize-bytes root))
      ;; One byte over: exactly one actionable warning, with size, threshold and both directories.
      (fleet-paths-write-atomically ctx (make-string (1+ fleet-core-context-warn-bytes) ?x))
      (should (= (1+ fleet-core-context-warn-bytes) (fleet-core-context-oversize-bytes root)))
      (let ((warning (fleet-core--context-warning root)))
        (should (string-match-p (format "%d bytes" (1+ fleet-core-context-warn-bytes)) warning))
        (should (string-match-p (format "%d-byte" fleet-core-context-warn-bytes) warning))
        (should (string-match-p (regexp-quote (fleet-core-context-detail-dir root)) warning))
        (should (string-match-p (regexp-quote (fleet-core-context-archive-dir root)) warning))
        (should (string-match-p "concise index" warning))
        (should (string-match-p "path plus why and when to read it" warning))
        (should (string-match-p "never loaded automatically at boot" warning)))
      ;; Once in the payload, and still once when a recovery summary is composed in.
      (should (= 1 (fleet-core-test-occurrences fleet-core-test-context-warning (funcall payload))))
      (should (= 1 (fleet-core-test-occurrences
                    fleet-core-test-context-warning
                    (funcall payload (fleet-core-recovery-summary store fleet)))))
      ;; Bytes, not characters: fewer characters than the threshold, more UTF-8 bytes.
      (let ((multibyte (make-string 33000 ?é)))
        (should (< (length multibyte) fleet-core-context-warn-bytes))
        (fleet-paths-write-atomically ctx multibyte)
        (should (= 66000 (fleet-core-context-oversize-bytes root)))
        (should (string-match-p "66000 bytes" (fleet-core--context-warning root))))
      ;; Boot proceeds: the oversized note is delivered, warning and all.
      (fleet-test-wait-op store (fleet-core-start-commander store (plist-get fleet :id)))
      (let* ((rt (fleet-store-get store "runtimes"
                                  (plist-get (fleet-store-get store "fleets" (plist-get fleet :id)) :commander-runtime-id)))
             (boot (plist-get (car fleet-test-fake-submissions) :text)))
        (should (equal (plist-get rt :lifecycle) "ready"))
        (should (= 1 (fleet-core-test-occurrences fleet-core-test-context-warning boot)))))))

(ert-deftest fleet-core-context-and-archive-files-are-never-boot-loaded ()
  "Progressive disclosure: only `about.md' and `commander/context.md' are
injected.  A file under `commander/context/' or `commander/archive/' stays out
of the payload even when `context.md' points at it by path."
  (fleet-test-with-fakes
    (let* ((fleet (fleet-core-create-fleet store "disclosure"))
           (root (plist-get fleet :artifact-root)))
      (fleet-test-write (expand-file-name "auth.md" (fleet-core-context-detail-dir root))
                        "SENTINEL-DETAIL-BODY\n")
      (fleet-test-write (expand-file-name "2026-09-01-superseded.md" (fleet-core-context-archive-dir root))
                        "SENTINEL-ARCHIVE-BODY\n")
      (fleet-paths-write-atomically
       (expand-file-name "commander/context.md" root)
       (format "# Index\n- `%s` — auth contract; read before retasking auth work.\n- `%s` — superseded plan.\n"
               (expand-file-name "auth.md" (fleet-core-context-detail-dir root))
               (expand-file-name "2026-09-01-superseded.md" (fleet-core-context-archive-dir root))))
      (let ((boot (fleet-core-commander-boot-payload store fleet '(:id "rt-unlaunched"))))
        (should (string-match-p "auth contract; read before retasking auth work" boot))
        (should-not (string-match-p "SENTINEL-DETAIL-BODY" boot))
        (should-not (string-match-p "SENTINEL-ARCHIVE-BODY" boot))))))

(ert-deftest fleet-core-context-directories-exist-for-new-and-pre-existing-fleets ()
  "A new fleet root carries both directories; a root created without them gains
them at commander start without any of its content being read or rewritten."
  (fleet-test-with-fakes
    (let* ((fleet (fleet-core-create-fleet store "dirs"))
           (root (plist-get fleet :artifact-root))
           (ctx (expand-file-name "commander/context.md" root))
           (existing (expand-file-name "notes.md" (fleet-core-context-detail-dir root))))
      (should (file-directory-p (fleet-core-context-detail-dir root)))
      (should (file-directory-p (fleet-core-context-archive-dir root)))
      ;; A pre-convention root: directories missing, handoff note present.
      (delete-directory (fleet-core-context-detail-dir root) t)
      (delete-directory (fleet-core-context-archive-dir root) t)
      (fleet-paths-write-atomically ctx "# Handoff\nkeep me exactly as I am\n")
      (let ((before (fleet-paths-sha256-file ctx)))
        (fleet-test-wait-op store (fleet-core-start-commander store (plist-get fleet :id)))
        (should (file-directory-p (fleet-core-context-detail-dir root)))
        (should (file-directory-p (fleet-core-context-archive-dir root)))
        (should (equal before (fleet-paths-sha256-file ctx)))
        (should (equal "# Handoff\nkeep me exactly as I am\n" (fleet-paths-read-file ctx))))
      ;; Ensuring is idempotent and leaves existing detail files alone.
      (fleet-test-write existing "detail\n")
      (fleet-core-ensure-context-dirs root)
      (should (equal "detail\n" (fleet-paths-read-file existing))))))

(ert-deftest fleet-core-dependencies-reject-cross-fleet-and-unknown-and-gate-start ()
  (fleet-test-with-fakes
    (let* ((f1 (fleet-core-test-fleet store "a")) (f2 (fleet-core-test-fleet store "b"))
           (t1 (fleet-core-test-study store f1 "one"))
           (t2 (fleet-core-create-task store f1 :name "two" :kind "study" :brief fleet-test-brief :dependencies (list (plist-get t1 :id))))
           (other (fleet-core-test-study store f2 "other")))
      (should t2)
      (fleet-test-should-fail 'invalid-dependency
        (fleet-core-create-task store f1 :name "three" :kind "study" :brief fleet-test-brief :dependencies (list (plist-get other :id))))
      (fleet-test-should-fail 'invalid-dependency
        (fleet-core-create-task store f1 :name "three" :kind "study" :brief fleet-test-brief :dependencies '("nope")))
      ;; start of dependent refused until prerequisite verified done
      (fleet-test-should-fail 'dependency-unsatisfied (fleet-core-start-task store (plist-get t2 :id))))))

(defun fleet-core-test-done-change-with-workspace-artifact (store tid)
  "Start change task TID, commit `work.txt', report done with it as a verified artifact.
Returns the worktree path."
  (fleet-core-test-start store tid)
  (let ((ws (plist-get (fleet-store-get store "tasks" tid) :workspace-path)))
    (fleet-git-test-git ws "config" "user.email" "t@e") (fleet-git-test-git ws "config" "user.name" "T")
    (fleet-git-test-commit ws "work.txt" "w\n" "work")
    (fleet-core-task-status store :runtime-id (fleet-core-test-runtime store tid) :phase "done"
                            :artifacts '((:kind "file" :rel-path "workspace/work.txt")))
    (should (plist-get (fleet-core-artifact-verify store :artifact-id (plist-get (fleet-store-query1 store "SELECT id FROM artifacts WHERE task_id = ?" tid) :id)
                                                   :actor "c" :accepted t)
                       :verified))
    ws))

(ert-deftest fleet-core-dependency-satisfied-by-a-torn-down-change-prerequisite ()
  "Live 2026-12-11: a change prerequisite verified and torn down kept its
dependent refused `dependency-unsatisfied' forever, because teardown removed
the worktree its `workspace/...' artifact had to be re-hashed in."
  (fleet-test-with-fakes
    (let* ((repo (fleet-git-test-repo "dep1"))
           (fid (fleet-core-test-fleet store "fl"))
           (pre (plist-get (fleet-core-create-task store fid :name "pre" :kind "change" :brief fleet-test-brief :repo repo :delivery "local-ready") :id))
           (dep (plist-get (fleet-core-create-task store fid :name "dep" :kind "study" :brief fleet-test-brief :dependencies (list pre)) :id)))
      (fleet-test-should-fail 'dependency-unsatisfied (fleet-core-start-task store dep))
      (let ((ws (fleet-core-test-done-change-with-workspace-artifact store pre)))
        (should (equal "done" (plist-get (fleet-test-wait-op store (plist-get (fleet-core-teardown-task store pre) :operation-id) 30) :state)))
        (should-not (file-exists-p ws))
        (should (equal "archived" (plist-get (fleet-store-get store "tasks" pre) :lifecycle)))
        (should (equal "done" (plist-get (fleet-core-test-start store dep) :state)))
        ;; the live predicate keeps its meaning: the digest went with the worktree
        (let ((task (fleet-store-get store "tasks" pre)))
          (should-not (fleet-core-task-verified-p store task))
          (should (fleet-core-dependency-satisfied-p store task)))))))

(ert-deftest fleet-core-dependency-is-not-satisfied-by-a-closed-prerequisite ()
  "Close archives unverifiable work, so it never stands in for teardown's proof,
even when every artifact row still says verified at the current revision."
  (fleet-test-with-fakes
    (let* ((repo (fleet-git-test-repo "dep2"))
           (fid (fleet-core-test-fleet store "fl"))
           (pre (plist-get (fleet-core-create-task store fid :name "pre" :kind "change" :brief fleet-test-brief :repo repo :delivery "local-ready") :id))
           (stale (plist-get (fleet-core-test-study store fid "stale") :id))
           (dep1 (plist-get (fleet-core-create-task store fid :name "dep1" :kind "study" :brief fleet-test-brief :dependencies (list pre)) :id))
           (dep2 (plist-get (fleet-core-create-task store fid :name "dep2" :kind "study" :brief fleet-test-brief :dependencies (list stale)) :id)))
      ;; verified change work whose worktree was removed by hand, then closed
      (let ((ws (fleet-core-test-done-change-with-workspace-artifact store pre)))
        (fleet-core-test-stop-runtime store (fleet-core-test-runtime store pre))
        (fleet-git-test-git repo "worktree" "remove" "--force" ws)
        (fleet-core-close-task store pre :reason "worktree removed by hand")
        (let ((task (fleet-store-get store "tasks" pre)))
          (should (equal "archived" (plist-get task :lifecycle)))
          (should (equal "done" (plist-get task :phase)))
          (should (eql 1 (plist-get (fleet-store-query1 store "SELECT verified FROM artifacts WHERE task_id = ?" pre) :verified)))
          (should-not (fleet-core-dependency-satisfied-p store task)))
        (fleet-test-should-fail 'dependency-unsatisfied (fleet-core-start-task store dep1)))
      ;; done with an unverified artifact, then closed
      (fleet-core-test-start store stale)
      (fleet-core-task-status store :runtime-id (fleet-core-test-runtime store stale) :phase "done"
                              :artifacts '((:kind "report" :rel-path "report.md")))
      (fleet-core-test-stop-runtime store (fleet-core-test-runtime store stale))
      (fleet-core-close-task store stale :reason "never verified")
      (should (equal "archived" (plist-get (fleet-store-get store "tasks" stale) :lifecycle)))
      (fleet-test-should-fail 'dependency-unsatisfied (fleet-core-start-task store dep2)))))

(ert-deftest fleet-core-brief-publish-crash-boundaries ()
  (fleet-test-with-fakes
    (let* ((fid (fleet-core-test-fleet store))
           (task (fleet-core-test-study store fid))
           (tid (plist-get task :id))
           (dir (fleet-core-task-dir store task)))
      ;; Simulate: file written, DB commit lost.
      (let* ((body (fleet-core--brief-text task "new scope text that is long enough to count\n" 2 "retask"))
             (hash (fleet-paths-sha256-string body))
             (op (fleet-core-operation-begin store "brief-publish" :fleet-id fid :task-id tid
                                             :intent (list :revision 2 :rel-path "briefs/0002.md" :hash hash))))
        (fleet-paths-write-atomically (expand-file-name "briefs/0002.md" dir) body)
        (should (= 1 (plist-get (fleet-store-get store "tasks" tid) :brief-revision)))
        (should (eq 'committed (fleet-core-recover-brief-operation store (fleet-store-get store "operations" op))))
        (should (= 2 (plist-get (fleet-store-get store "tasks" tid) :brief-revision)))
        (should (fleet-core-brief-runnable-p store (fleet-store-get store "tasks" tid))))
      ;; Simulate: intent recorded, file never written.
      (let ((op (fleet-core-operation-begin store "brief-publish" :fleet-id fid :task-id tid
                                            :intent (list :revision 3 :rel-path "briefs/0003.md" :hash "deadbeef"))))
        (should (eq 'failed (fleet-core-recover-brief-operation store (fleet-store-get store "operations" op))))
        (should (= 2 (plist-get (fleet-store-get store "tasks" tid) :brief-revision))))
      ;; Tampered brief file => not runnable, start refused.
      (fleet-paths-write-atomically (expand-file-name "briefs/0002.md" dir) "tampered\n")
      (should-not (fleet-core-brief-runnable-p store (fleet-store-get store "tasks" tid)))
      (fleet-test-should-fail 'brief-not-runnable (fleet-core-start-task store tid)))))

(ert-deftest fleet-core-start-study-task-with-fakes ()
  (fleet-test-with-fakes
    (let* ((fid (fleet-core-test-fleet store))
           (task (fleet-core-test-study store fid))
           (tid (plist-get task :id))
           (op (fleet-core-test-start store tid)))
      (should (equal (plist-get op :state) "done"))
      (let ((task (fleet-store-get store "tasks" tid)))
        (should (equal (plist-get task :lifecycle) "active"))
        (should (equal (plist-get task :phase) "working"))
        (should (file-directory-p (plist-get task :workspace-path)))
        (let ((rt (fleet-store-get store "runtimes" (plist-get task :current-runtime-id))))
          (should (equal (plist-get rt :lifecycle) "ready"))
          (should (equal (plist-get rt :role) "operator"))
          (should (file-exists-p (fleet-paths-credential-file (plist-get rt :id))))
          (should (= #o600 (file-modes (fleet-paths-credential-file (plist-get rt :id)))))
          (should (file-exists-p (expand-file-name "launch.json" (fleet-core--run-dir store rt))))
          ;; launch.json records names only, never the credential token
          (let ((launch (fleet-paths-read-file (expand-file-name "launch.json" (fleet-core--run-dir store rt)))))
            (should (string-match-p "FLEET_CREDENTIAL_FILE" launch))
            (should-not (string-match-p "token" launch)))))
      ;; boot message durable and accepted
      (let ((m (fleet-store-query1 store "SELECT * FROM messages WHERE origin = 'boot' AND task_id = ?" tid)))
        (should (equal (plist-get m :state) "accepted"))
        (should (string-match-p "## Brief" (plist-get m :text)))
        (should (string-match-p "revision 1" (plist-get m :text))))
      ;; a second start is refused while the runtime lives
      (fleet-test-should-fail 'task-not-startable (fleet-core-start-task store tid)))))

(ert-deftest fleet-core-start-action-idempotent ()
  (fleet-test-with-fakes
    (let* ((fid (fleet-core-test-fleet store))
           (tid (plist-get (fleet-core-test-study store fid) :id))
           (actor (fleet-core-actor-commander fid))
           (r1 (fleet-core-start-task store tid :actor actor :action-id "start-1")))
      (fleet-test-wait-op store (plist-get r1 :operation-id))
      (let ((r2 (fleet-core-start-task store tid :actor actor :action-id "start-1")))
        (should (plist-get r2 :replayed))
        (should (equal (plist-get r2 :operation-id) (plist-get r1 :operation-id))))
      (fleet-test-should-fail 'action-payload-mismatch
        (fleet-core-start-task store tid :actor actor :action-id "start-1" :expected-revision 99))
      (should (= 1 (fleet-store-scalar store "SELECT COUNT(*) FROM runtimes WHERE task_id = ?" tid))))))

(ert-deftest fleet-core-start-failure-keeps-brief-and-suspends ()
  (fleet-test-with-fakes
    (let* ((fid (fleet-core-test-fleet store))
           (tid (plist-get (fleet-core-test-study store fid) :id)))
      (setq fleet-test-fake-turn 'reject)
      (let ((op (fleet-core-test-start store tid)))
        (should (equal (plist-get op :state) "failed"))
        (should (string-match-p "boot payload rejected" (plist-get op :error))))
      (let ((task (fleet-store-get store "tasks" tid)))
        (should (equal (plist-get task :lifecycle) "suspended"))
        (should (fleet-core-brief-runnable-p store task))
        (should (equal (plist-get (fleet-store-get store "runtimes" (plist-get task :current-runtime-id)) :lifecycle) "stopped")))
      ;; an actionable operation-failed event exists for the commander
      (should (cl-some (lambda (r) (equal (plist-get r :kind) "operation-failed")) (fleet-store-pending-receipts store fid)))
      ;; retry allowed after stop proof
      (setq fleet-test-fake-turn 'finish)
      (should (equal (plist-get (fleet-core-test-start store tid) :state) "done")))))

(ert-deftest fleet-core-status-acceptance-rules ()
  (fleet-test-with-fakes
    (let* ((fid (fleet-core-test-fleet store))
           (tid (plist-get (fleet-core-test-study store fid) :id)))
      (fleet-core-test-start store tid)
      (let ((rt (fleet-core-test-runtime store tid)))
        ;; unknown / stale runtime refused
        (fleet-test-should-fail 'stale-runtime (fleet-core-task-status store :runtime-id "nope" :phase "working"))
        ;; invalid phase
        (fleet-test-should-fail 'invalid-status (fleet-core-task-status store :runtime-id rt :phase "flying"))
        ;; needs-decision requires question; creates decision + actionable receipt
        (fleet-test-should-fail 'invalid-status (fleet-core-task-status store :runtime-id rt :phase "needs-decision"))
        (let ((r (fleet-core-task-status store :runtime-id rt :phase "needs-decision" :detail "retain offsets?"
                                         :decision '(:question "Retain source offsets?" :options ("yes" "no") :recommendation "yes"))))
          (should (plist-get r :decision-id))
          (should (equal "open" (plist-get (fleet-store-get store "decisions" (plist-get r :decision-id)) :state)))
          (should (cl-some (lambda (x) (equal (plist-get x :kind) "decision-requested")) (fleet-store-pending-receipts store fid)))
          ;; two distinct questions both survive
          (let ((r2 (fleet-core-task-status store :runtime-id rt :phase "needs-decision" :decision '(:question "Second question?"))))
            (should-not (equal (plist-get r2 :decision-id) (plist-get r :decision-id))))
          (should (= 2 (fleet-store-scalar store "SELECT COUNT(*) FROM decisions WHERE task_id = ? AND state = 'open'" tid)))
          ;; resolve requires exact id; human authority not needed for commander-authority decision
          (fleet-test-should-fail 'no-such-decision (fleet-core-decision-resolve store :decision-id "x" :answer "yes" :actor "c" :authority "commander"))
          (should (plist-get (fleet-core-decision-resolve store :decision-id (plist-get r :decision-id) :answer "yes" :actor "c" :authority "commander") :ok))
          (fleet-test-should-fail 'decision-closed (fleet-core-decision-resolve store :decision-id (plist-get r :decision-id) :answer "no" :actor "c" :authority "commander")))
        ;; done needs an artifact
        (fleet-test-should-fail 'invalid-status (fleet-core-task-status store :runtime-id rt :phase "done"))
        (should (plist-get (fleet-core-task-status store :runtime-id rt :phase "done" :detail "report written"
                                                   :artifacts '((:kind "report" :rel-path "report.md")))
                           :ok))
        ;; terminal phase cannot revert
        (fleet-test-should-fail 'terminal-phase (fleet-core-task-status store :runtime-id rt :phase "working"))
        ;; the runtime remains busy/idle independently of the done phase (facts stay separate)
        (should (equal "done" (plist-get (fleet-store-get store "tasks" tid) :phase)))
        (should (equal "active" (plist-get (fleet-store-get store "tasks" tid) :lifecycle)))))))

(defun fleet-core-test-iso (secs)
  "ISO-8601 timestamp SECS seconds after now (negative for the past)."
  (format-time-string "%Y-%m-%dT%H:%M:%S.%3NZ" (time-add nil (seconds-to-time secs)) t))

(defun fleet-core-test-iso-after (iso secs)
  "ISO-8601 timestamp SECS whole seconds after the `fleet-paths-now'-style ISO.
Integer millisecond arithmetic: a float sum can print as .569 for .570 and
turn an exact threshold into 299.999 s."
  (let ((ms (if (string-match "\\.\\([0-9]\\{3\\}\\)Z\\'" iso) (string-to-number (match-string 1 iso)) 0)))
    (format-time-string "%Y-%m-%dT%H:%M:%S.%3NZ" (time-add (date-to-time iso) (cons (+ ms (* secs 1000)) 1000)) t)))

(ert-deftest fleet-core-decision-resolve-records-relay-and-wakes-the-fleet-that-must-deliver ()
  "Human authority asserted by a runtime is a relay and needs relay evidence;
the row and event keep it.  Resolution by the fleet's own commander is a
plain fact (it delivers itself); resolution by anyone else — a root commander
into a lieutenant's fleet, or the human — is actionable for that fleet, whose
commander still has to deliver the answer."
  (fleet-test-with-fakes
    (let* ((rid (fleet-core-test-fleet store "workshop"))
           (lid (plist-get (fleet-core-create-fleet store "frontend" :parent-id rid :charter "UI") :id))
           (tid (plist-get (fleet-core-test-study store lid "nav") :id))
           (root (fleet-core-actor-commander rid)) (lt (fleet-core-actor-commander lid)))
      (fleet-core-test-start store tid)
      (let* ((rt (fleet-core-test-runtime store tid))
             (ask (lambda (q auth) (plist-get (fleet-core-task-status store :runtime-id rt :phase "needs-decision" :detail q
                                                                      :decision (list :question q :authority auth))
                                              :decision-id)))
             (h1 (funcall ask "Delete the branch?" "human"))
             (h2 (funcall ask "Spend on the paid API?" "human"))
             (c1 (funcall ask "Tabs or spaces?" "commander"))
             (receipts (lambda () (fleet-store-scalar store "SELECT COUNT(*) FROM event_receipts r JOIN events e ON e.id = r.event_id WHERE e.kind = 'decision-resolved' AND r.fleet_id = ?" lid))))
        ;; A runtime claiming human authority without relay evidence is refused; commander authority on a human row too.
        (fleet-test-should-fail 'forbidden (fleet-core-decision-resolve store :decision-id h1 :answer "no" :actor root :authority "human"))
        (fleet-test-should-fail 'forbidden (fleet-core-decision-resolve store :decision-id h1 :answer "no" :actor root :authority "human" :evidence '(:text "chat")))
        (fleet-test-should-fail 'forbidden (fleet-core-decision-resolve store :decision-id h1 :answer "no" :actor lt :authority "commander"))
        (should (equal "open" (plist-get (fleet-store-get store "decisions" h1) :state)))
        ;; Relay by the root: recorded with its evidence, actionable for the lieutenant's fleet.
        (let ((r (fleet-core-decision-resolve store :decision-id h1 :answer "no" :actor root :authority "human"
                                              :evidence (list :owner-relayed t :relayed-by-runtime "rt-root" :relayed-by-fleet rid :lieutenant-fleet-id lid))))
          (should (equal lid (plist-get r :fleet-id)))
          (should (equal "human" (plist-get r :authority)))
          (should (eq t (plist-get r :actionable))))
        (let ((ev (fleet-store-unjson (plist-get (fleet-store-get store "decisions" h1) :evidence))))
          (should (equal "rt-root" (plist-get ev :relayed-by-runtime)))
          (should (equal lid (plist-get ev :lieutenant-fleet-id))))
        (should (= 1 (funcall receipts)))
        ;; The human directly: no relay evidence needed, still actionable for the fleet.
        (should (eq t (plist-get (fleet-core-decision-resolve store :decision-id h2 :answer "yes" :actor fleet-core-actor-human :authority "human") :actionable)))
        (should (= 2 (funcall receipts)))
        ;; The fleet's own commander ruling on its own row: a fact, not a wake.
        (should (eq :false (plist-get (fleet-core-decision-resolve store :decision-id c1 :answer "spaces" :actor lt :authority "commander") :actionable)))
        (should (= 2 (funcall receipts)))
        (should (= 3 (fleet-store-scalar store "SELECT COUNT(*) FROM events WHERE kind = 'decision-resolved' AND fleet_id = ?" lid)))))))

(defun fleet-core-test-system-messages (store rt)
  "`system' messages queued for runtime RT, oldest first."
  (fleet-store-query store "SELECT * FROM messages WHERE target_runtime_id = ? AND origin = 'system' ORDER BY created_at" rt))

(defun fleet-core-test-wait-events (store tid kind)
  "Events of KIND for task TID, oldest first, payload decoded into :p."
  (mapcar (lambda (e) (append e (list :p (fleet-store-unjson (plist-get e :payload)))))
          (fleet-store-query store "SELECT * FROM events WHERE task_id = ? AND kind = ? ORDER BY seq" tid kind)))

(defun fleet-core-test-receipts (store fid kind)
  "Pending receipts of FID for events of KIND."
  (fleet-store-scalar store "SELECT COUNT(*) FROM event_receipts r JOIN events e ON e.id = r.event_id WHERE e.kind = ? AND r.fleet_id = ? AND r.state = 'pending'" kind fid))

(ert-deftest fleet-core-wait-deadline-wakes-the-operator-not-the-supervisor ()
  "Report §3.2 item 2 (openclaw Dec 13-14: 56 deadline wakes of the lieutenant,
each relayed by hand to the operator).  An expired plain wait clears its
deadline, appends a non-actionable `wait-deadline-expired' naming the
message, and queues one `system' message for the task's current operator,
pinned to its brief revision.  No receipt: the supervisor is not woken."
  (fleet-test-with-fakes
    (let* ((fid (fleet-core-test-fleet store))
           (tid (plist-get (fleet-core-test-study store fid) :id))
           (sunk nil))
      (fleet-core-test-start store tid)
      (let ((rt (fleet-core-test-runtime store tid))
            (fleet-core-operator-message-sink (lambda (rid) (push rid sunk))))
        (fleet-core-task-status store :runtime-id rt :phase "paused" :detail "waiting: CI"
                                :wait (list :reason "CI run 42" :deadline "2000-01-01T00:00:00.000Z"))
        (should (= 1 (fleet-core-expire-waits store)))
        (should (= 0 (fleet-core-expire-waits store)))
        (let* ((ev (car (fleet-core-test-wait-events store tid "wait-deadline-expired")))
               (msgs (fleet-core-test-system-messages store rt))
               (m (car msgs)))
          (should (eql 0 (plist-get ev :actionable)))
          (should (equal rt (plist-get ev :runtime-id)))
          (should (equal rt (plist-get (plist-get ev :p) :delivered-to)))
          (should (equal (plist-get m :id) (plist-get (plist-get ev :p) :message-id)))
          (should-not (plist-get (plist-get ev :p) :fallback))
          (should (= 1 (length msgs)))
          (should (equal "queued" (plist-get m :state)))
          (should (equal "fleet" (plist-get m :sender)))
          (should (equal tid (plist-get m :task-id)))
          (should (eql 1 (plist-get m :brief-revision)))
          (should (string-match-p "your wait \"CI run 42\" reached its deadline" (plist-get m :text)))
          (should (string-match-p "Do the check now" (plist-get m :text))))
        (should (= 0 (fleet-core-test-receipts store fid "wait-deadline-expired")))
        (should (equal (list rt) sunk))
        (let ((task (fleet-store-get store "tasks" tid)))
          (should (null (plist-get task :wait-deadline)))
          (should (equal "wait expired: CI run 42" (plist-get task :detail))))
        ;; a healthy wait in the future (within the maximum) is untouched
        (fleet-core-task-status store :runtime-id rt :phase "paused" :wait (list :reason "later" :deadline (fleet-core-test-iso (* 50 60))))
        (should (= 0 (fleet-core-expire-waits store)))
        (should (= 1 (length (fleet-core-test-system-messages store rt))))))))

(ert-deftest fleet-core-wait-deadline-falls-back-to-the-supervisor ()
  "When the operator cannot take the message -- its runtime is not ready, its
connection is gone, or its fleet is parking/parked so operator messages are
held -- nothing is queued and the expiry is actionable for the supervisor,
with the reason in :fallback.  The fact is never lost."
  (fleet-test-with-fakes
    (let* ((fid (fleet-core-test-fleet store))
           (tid (plist-get (fleet-core-test-study store fid) :id)))
      (fleet-core-test-start store tid)
      (let* ((rt (fleet-core-test-runtime store tid))
             (past "2000-01-01T00:00:00.000Z")
             (conn (fleet-eca-conn rt)))
        (cl-flet ((expire-with (setup undo expected)
                    (fleet-core-task-status store :runtime-id rt :phase "paused" :detail "waiting" :wait (list :reason "r" :deadline past))
                    (funcall setup)
                    (let ((before (fleet-core-test-receipts store fid "wait-deadline-expired")))
                      (should (= 1 (fleet-core-expire-waits store)))
                      (let ((ev (car (last (fleet-core-test-wait-events store tid "wait-deadline-expired")))))
                        (should (eql 1 (plist-get ev :actionable)))
                        (should (string-match-p expected (plist-get (plist-get ev :p) :fallback)))
                        (should-not (plist-get (plist-get ev :p) :message-id)))
                      (should (= (1+ before) (fleet-core-test-receipts store fid "wait-deadline-expired"))))
                    (funcall undo)
                    (should (= 0 (length (fleet-core-test-system-messages store rt))))))
          ;; the fleet is parked or parking: operator messages would be held
          (dolist (life '("parking" "parked"))
            (expire-with (lambda () (fleet-store-transaction store (fleet-store-update store "fleets" fid (list :lifecycle life))))
                         (lambda () (fleet-store-transaction store (fleet-store-update store "fleets" fid (list :lifecycle "active"))))
                         (concat "fleet " life)))
          ;; no ready runtime
          (expire-with (lambda () (fleet-store-transaction store (fleet-store-update store "runtimes" rt (list :lifecycle "lost"))))
                       (lambda () (fleet-store-transaction store (fleet-store-update store "runtimes" rt (list :lifecycle "ready"))))
                       "operator runtime lost")
          ;; the row says ready but this Emacs holds no connection to it
          (expire-with (lambda () (remhash rt fleet-eca--conns))
                       (lambda () (puthash rt conn fleet-eca--conns))
                       "connection not ready"))
        ;; and with everything restored the operator is reached again
        (fleet-core-task-status store :runtime-id rt :phase "paused" :detail "waiting" :wait (list :reason "r" :deadline past))
        (should (= 1 (fleet-core-expire-waits store)))
        (should (= 1 (length (fleet-core-test-system-messages store rt))))))))

(defun fleet-core-test-probe-wait (store rt &rest probe)
  "Declare a condition wait for RT with PROBE (core keys) and a 2-hour horizon.
Returns the wait's `task-paused' event id."
  (fleet-core-task-status store :runtime-id rt :phase "paused" :detail "waiting: settle run"
                          :wait (list :reason "settle run" :deadline (or (plist-get probe :horizon) (fleet-core-test-iso 7200))
                                      :probe (cl-loop for (k v) on probe by #'cddr unless (eq k :horizon) append (list k v))))
  (plist-get (fleet-store-query1 store "SELECT id FROM events WHERE runtime_id = ? AND kind = 'task-paused' ORDER BY seq DESC LIMIT 1" rt) :id))

(defun fleet-core-test-probe-state (store tid)
  "Probe schedule of task TID parsed from its detail."
  (fleet-core-probe-state (plist-get (fleet-store-get store "tasks" tid) :detail)))

(ert-deftest fleet-core-probe-not-yet-backs-off-then-fires-to-the-operator ()
  "Report §4.1.  A condition wait records its probe in the `task-paused'
payload and its schedule in the detail, first run due at once.  Exit 1 is
\"not yet\": the interval grows by the backoff up to max_every_sec and the
probe is not run again before it is due.  Exit 0 fires: the horizon clears,
a non-actionable `wait-probe-fired' carries the output head and the operator
gets a `system' message quoting it.  No supervisor receipt at any point."
  (fleet-test-with-fakes
    (let* ((fid (fleet-core-test-fleet store))
           (tid (plist-get (fleet-core-test-study store fid) :id)))
      (fleet-core-test-start store tid)
      (let* ((rt (fleet-core-test-runtime store tid))
             (eid (fleet-core-test-probe-wait store rt :argv ["sh" "-c" "test -f done"] :every-sec 60 :backoff 2.5 :max-every-sec 200 :timeout-sec 20))
             (payload (fleet-store-unjson (plist-get (fleet-store-query1 store "SELECT payload FROM events WHERE id = ?" eid) :payload)))
             (t0 (fleet-paths-now)))
        ;; spec in the payload, schedule in the detail
        (should (equal ["sh" "-c" "test -f done"] (plist-get (plist-get (plist-get payload :wait) :probe) :argv)))
        (should (eql 60 (plist-get (plist-get (plist-get payload :wait) :probe) :every-sec)))
        (let ((st (fleet-core-test-probe-state store tid)))
          (should (eql 0 (plist-get st :n)))
          (should (eql 60 (plist-get st :every)))
          (should (equal "waiting: settle run" (plist-get st :tail))))
        ;; first run at once; not yet -> 60 * 2.5 = 150
        (setq fleet-test-fake-probe-results (list '(:exit 1 :output "runs=0\n")))
        (should (= 1 (fleet-core-run-due-probes store)))
        (let ((call (car fleet-test-fake-probe-calls)))
          (should (equal '("sh" "-c" "test -f done") (plist-get call :argv)))
          (should (eql 20 (plist-get call :timeout-sec)))
          (should (equal (plist-get (fleet-store-get store "tasks" tid) :workspace-path) (plist-get call :cwd))))
        (let ((st (fleet-core-test-probe-state store tid)))
          (should (eql 1 (plist-get st :n)))
          (should (equal "1" (plist-get st :exit)))
          (should (eql 150 (plist-get st :every)))
          (should (eql 0 (plist-get st :errors))))
        ;; not due yet: nothing runs
        (should (= 0 (fleet-core-run-due-probes store)))
        (should (= 0 (fleet-core-run-due-probes store (fleet-core-test-iso-after t0 100))))
        (should (= 1 (length fleet-test-fake-probe-calls)))
        ;; due: runs again; 150 * 2.5 is capped at 200
        (setq fleet-test-fake-probe-results (list '(:exit 1 :output "runs=0\n")))
        (should (= 1 (fleet-core-run-due-probes store (fleet-core-test-iso-after t0 160))))
        (should (eql 200 (plist-get (fleet-core-test-probe-state store tid) :every)))
        (should (= 0 (length (fleet-core-test-system-messages store rt))))
        ;; exit 0 fires the wait
        (setq fleet-test-fake-probe-results (list '(:exit 0 :output "runs=1\n")))
        (should (= 1 (fleet-core-run-due-probes store (fleet-core-test-iso-after t0 400))))
        (let* ((task (fleet-store-get store "tasks" tid))
               (ev (car (fleet-core-test-wait-events store tid "wait-probe-fired")))
               (m (car (fleet-core-test-system-messages store rt))))
          (should (null (plist-get task :wait-deadline)))
          (should-not (fleet-core-probe-state (plist-get task :detail)))
          (should (string-match-p "condition met after 3 probe" (plist-get task :detail)))
          (should (eql 0 (plist-get ev :actionable)))
          (should (equal "condition-met" (plist-get (plist-get ev :p) :outcome)))
          (should (equal "runs=1\n" (plist-get (plist-get ev :p) :output)))
          (should (eql 3 (plist-get (plist-get ev :p) :probes)))
          (should (equal (plist-get m :id) (plist-get (plist-get ev :p) :message-id)))
          (should (string-match-p "your condition wait \"settle run\" fired" (plist-get m :text)))
          (should (string-match-p "runs=1" (plist-get m :text))))
        (should (= 0 (fleet-core-test-receipts store fid "wait-probe-fired")))
        ;; a fired wait is never probed again
        (should (= 0 (fleet-core-run-due-probes store (fleet-core-test-iso-after t0 4000))))
        (should (= 3 (length fleet-test-fake-probe-calls)))))))

(ert-deftest fleet-core-probe-errors-fire-after-a-streak-and-horizon-stops-the-wait ()
  "Anything but exit 0/1 -- another exit, a timeout, a spawn failure -- is an
error that keeps the interval; a \"not yet\" resets the streak; three in a
row fire the wait with the error.  A horizon reached without firing sends
the operator the stop-and-report instruction.  A result for a superseded
wait is ignored."
  (fleet-test-with-fakes
    (let* ((fid (fleet-core-test-fleet store))
           (tid (plist-get (fleet-core-test-study store fid) :id)))
      (fleet-core-test-start store tid)
      (let* ((rt (fleet-core-test-runtime store tid))
             (_ (fleet-core-test-probe-wait store rt :argv ["probe"] :every-sec 60 :backoff 2.0))
             (t0 (fleet-paths-now)))
        (cl-flet ((run (secs result)
                    (setq fleet-test-fake-probe-results (list result))
                    (should (= 1 (fleet-core-run-due-probes store (fleet-core-test-iso-after t0 secs))))
                    (fleet-core-test-probe-state store tid)))
          (should (eql 1 (plist-get (run 0 '(:exit 7 :output "boom")) :errors)))
          (should (eql 60 (plist-get (fleet-core-test-probe-state store tid) :every)))
          (should (equal "7" (plist-get (fleet-core-test-probe-state store tid) :exit)))
          (should (eql 2 (plist-get (run 100 '(:exit 124 :timed-out t :output "")) :errors)))
          (should (equal "timeout" (plist-get (fleet-core-test-probe-state store tid) :exit)))
          ;; not yet resets the streak and backs off
          (let ((st (run 200 '(:exit 1 :output ""))))
            (should (eql 0 (plist-get st :errors)))
            (should (eql 120 (plist-get st :every))))
          (should (eql 1 (plist-get (run 400 '(:exit -1 :output "" :error "spawn failed")) :errors)))
          (should (equal "spawn-error" (plist-get (fleet-core-test-probe-state store tid) :exit)))
          (should (eql 2 (plist-get (run 600 '(:exit 2 :output "")) :errors)))
          (should (= 0 (length (fleet-core-test-system-messages store rt))))
          (setq fleet-test-fake-probe-results (list '(:exit 3 :output "no such table")))
          (should (= 1 (fleet-core-run-due-probes store (fleet-core-test-iso-after t0 800)))))
        (let ((ev (car (fleet-core-test-wait-events store tid "wait-probe-fired")))
              (m (car (fleet-core-test-system-messages store rt))))
          (should (equal "probe-errors" (plist-get (plist-get ev :p) :outcome)))
          (should (eql 3 (plist-get (plist-get ev :p) :errors)))
          (should (eql 0 (plist-get ev :actionable)))
          (should (string-match-p "probe failed 3 times in a row (last: 3)" (plist-get m :text)))
          (should (string-match-p "no such table" (plist-get m :text))))
        (should (null (plist-get (fleet-store-get store "tasks" tid) :wait-deadline)))
        ;; a stale result (an older wait) changes nothing
        (let ((old (fleet-core-test-probe-wait store rt :argv ["probe"])))
          (fleet-core-test-probe-wait store rt :argv ["probe2"])
          (let ((before (fleet-store-get store "tasks" tid)))
            (should-not (fleet-core-probe-result store tid old '(:exit 0 :output "x")))
            (should (equal (plist-get before :detail) (plist-get (fleet-store-get store "tasks" tid) :detail)))
            (should (plist-get (fleet-store-get store "tasks" tid) :wait-deadline))))
        ;; horizon: a probe wait whose horizon passed is closed with the stop instruction
        (fleet-core-test-probe-wait store rt :argv ["probe"] :horizon (fleet-core-test-iso -1))
        (setq fleet-test-fake-probe-results nil)
        (should (= 0 (fleet-core-run-due-probes store)))
        (should (= 1 (fleet-core-expire-waits store)))
        (let ((ev (car (last (fleet-core-test-wait-events store tid "wait-deadline-expired"))))
              (m (car (last (fleet-core-test-system-messages store rt)))))
          (should (eql 0 (plist-get ev :actionable)))
          (should (eq t (plist-get (plist-get ev :p) :probe)))
          (should (string-match-p "reached its horizon .* without firing (0 probe(s))" (plist-get m :text)))
          (should (string-match-p "Stop waiting" (plist-get m :text)))
          (should (string-match-p "report `done` or `blocked`" (plist-get m :text)))
          (should (string-match-p "the user decides" (plist-get m :text))))
        (should (string-match-p "wait horizon reached" (plist-get (fleet-store-get store "tasks" tid) :detail)))
        ;; the horizon fallback follows the deadline rule: unreachable operator -> supervisor
        (fleet-core-test-probe-wait store rt :argv ["probe"] :horizon (fleet-core-test-iso -1))
        (fleet-store-transaction store (fleet-store-update store "fleets" fid (list :lifecycle "parked")))
        (should (= 1 (fleet-core-expire-waits store)))
        (should (eql 1 (plist-get (car (last (fleet-core-test-wait-events store tid "wait-deadline-expired"))) :actionable)))))))

(ert-deftest fleet-core-probes-run-one-per-task-four-in-all-never-stacked ()
  "At most one probe per task and `fleet-core-probe-max-in-flight' in all; a
running probe is skipped, not stacked, and a due probe beyond the cap starts
at a later tick.  The kill switch stops running probes and refuses new ones."
  (fleet-test-with-fakes
    (let* ((fid (fleet-core-test-fleet store))
           (tids (cl-loop for i from 1 to 5 collect (plist-get (fleet-core-test-study store fid (format "s%d" i)) :id))))
      (dolist (tid tids) (fleet-core-test-start store tid))
      (dolist (tid tids) (fleet-core-test-probe-wait store (fleet-core-test-runtime store tid) :argv ["probe"]))
      (setq fleet-test-fake-probe-results (make-list 5 'hang))
      (should (= 4 (fleet-core-run-due-probes store)))
      (should (= 0 (fleet-core-run-due-probes store)))
      (should (= 4 (hash-table-count fleet-core--probes-in-flight)))
      (should (= 4 (length fleet-test-fake-probe-calls)))
      (should (= 4 (length (cl-remove-duplicates (mapcar (lambda (c) (plist-get c :task-id)) fleet-test-fake-probe-calls) :test #'equal))))
      ;; one answers: its slot frees and the fifth task starts; the answered one is not yet due again
      (let* ((first (car (last fleet-test-fake-probe-calls))))
        (funcall (plist-get first :callback) '(:exit 1 :output ""))
        (should (= 3 (hash-table-count fleet-core--probes-in-flight)))
        (should (= 1 (fleet-core-run-due-probes store)))
        (should (= 4 (hash-table-count fleet-core--probes-in-flight)))
        (should (= 5 (length (cl-remove-duplicates (mapcar (lambda (c) (plist-get c :task-id)) fleet-test-fake-probe-calls) :test #'equal))))
        ;; a duplicate answer of the same run is harmless
        (funcall (plist-get first :callback) '(:exit 0 :output ""))
        (should (= 4 (hash-table-count fleet-core--probes-in-flight)))
        (should (= 0 (fleet-store-scalar store "SELECT COUNT(*) FROM events WHERE kind = 'wait-probe-fired'"))))
      ;; kill switch
      (clrhash fleet-core--probes-in-flight)
      (let ((fleet-wait-probes-enabled nil))
        (should (= 0 (fleet-core-run-due-probes store)))
        (fleet-test-should-fail 'probes-disabled
          (fleet-core-test-probe-wait store (fleet-core-test-runtime store (car tids)) :argv ["probe"]))))))

(ert-deftest fleet-core-probe-resumes-after-an-owner-restart ()
  "Persistence without a schema change: the spec is in the `task-paused'
payload and the schedule in tasks.detail.  After a restart (fresh in-flight
table, reopened store) a due probe runs at the first tick with the recorded
argv and interval; one interrupted mid-run (its next time already past) runs
again; one not yet due keeps waiting."
  (fleet-test-with-fakes
    (let* ((fid (fleet-core-test-fleet store))
           (tid (plist-get (fleet-core-test-study store fid) :id)))
      (fleet-core-test-start store tid)
      (let* ((rt (fleet-core-test-runtime store tid))
             (t0 (fleet-paths-now)))
        (fleet-core-test-probe-wait store rt :argv ["sqlite3" "-readonly" "x.db" "select 1"] :every-sec 900)
        ;; interrupted: the run started, then the owner died before it answered
        (setq fleet-test-fake-probe-results (list 'hang))
        (should (= 1 (fleet-core-run-due-probes store)))
        (fleet-store-close store)
        (setq store (fleet-store-open (fleet-paths-db-file)))
        (let ((fleet-core--probes-in-flight (make-hash-table :test 'equal)))
          (setq fleet-test-fake-probe-results (list '(:exit 1 :output "")))
          (should (= 1 (fleet-core-run-due-probes store)))
          (should (equal '("sqlite3" "-readonly" "x.db" "select 1") (plist-get (car fleet-test-fake-probe-calls) :argv)))
          (should (eql 900 (plist-get (fleet-core-test-probe-state store tid) :every))))
        ;; restart again while not due: nothing runs until it is
        (fleet-store-close store)
        (setq store (fleet-store-open (fleet-paths-db-file)))
        (let ((fleet-core--probes-in-flight (make-hash-table :test 'equal)))
          (should (= 0 (fleet-core-run-due-probes store (fleet-core-test-iso-after t0 600))))
          (setq fleet-test-fake-probe-results (list '(:exit 0 :output "ok")))
          (should (= 1 (fleet-core-run-due-probes store (fleet-core-test-iso-after t0 960))))
          (should (= 1 (length (fleet-core-test-wait-events store tid "wait-probe-fired")))))))))

(ert-deftest fleet-core-wait-refuses-terminal-jobs-far-deadlines-and-foreign-jobs ()
  "A wait on one's own external job that is already terminal does not pause:
the result returns the job's state and disposition so the operator continues
with the outcome rather than sleeping until a deadline on a job that will
never change.  Deadlines must be ISO-8601 and within
`fleet-wait-deadline-max-sec'; another task's job id is refused.  No refusal
writes anything."
  (fleet-test-with-fakes
    (let* ((fleet-wait-deadline-max-sec 3600)
           (fid (fleet-core-test-fleet store "alpha"))
           (t1 (plist-get (fleet-core-test-study store fid "one") :id))
           (t2 (plist-get (fleet-core-test-study store fid "two") :id))
           (f2 (fleet-core-test-fleet store "beta"))
           (t3 (plist-get (fleet-core-test-study store f2 "three") :id)))
      (fleet-core-test-start store t1) (fleet-core-test-start store t2) (fleet-core-test-start store t3)
      (let* ((rt1 (fleet-core-test-runtime store t1)) (rt2 (fleet-core-test-runtime store t2)) (rt3 (fleet-core-test-runtime store t3))
             (jid (plist-get (fleet-core-external-job store :runtime-id rt1 :system "ci" :job-ref "run/1" :state "running") :job-id))
             (paused-events (lambda (tid) (fleet-store-scalar store "SELECT COUNT(*) FROM events WHERE kind = 'task-paused' AND task_id = ?" tid)))
             (soon (fleet-core-test-iso 600)))
        ;; a running job pauses as declared
        (let ((r (fleet-core-task-status store :runtime-id rt1 :phase "paused" :detail "waiting: CI" :wait (list :reason "CI" :deadline soon :job-id jid))))
          (should (equal "paused" (plist-get r :phase)))
          (should-not (plist-member r :paused))
          (should (equal "paused" (plist-get (fleet-store-get store "tasks" t1) :phase))))
        (fleet-core-task-status store :runtime-id rt1 :phase "working" :detail "checking")
        ;; every terminal state short-circuits; unknown still pauses
        (dolist (state '("completed" "failed" "cancelled"))
          (fleet-core-external-job store :runtime-id rt1 :job-id jid :state state :disposition (format "%s-disposition" state))
          (let* ((before (funcall paused-events t1))
                 (r (fleet-core-task-status store :runtime-id rt1 :phase "paused" :detail "waiting: CI" :wait (list :reason "CI" :deadline soon :job-id jid))))
            (should (eq t (plist-get r :ok)))
            (should (eq :false (plist-get r :paused)))
            (should (equal t1 (plist-get r :task-id)))
            (should (equal "working" (plist-get r :phase)))
            (should (equal jid (plist-get r :job-id)))
            (should (equal state (plist-get r :job-state)))
            (should (equal (format "%s-disposition" state) (plist-get r :disposition)))
            (should (string-match-p (format "already %s" state) (plist-get r :message)))
            (let ((task (fleet-store-get store "tasks" t1)))
              (should (equal "working" (plist-get task :phase)))
              (should (null (plist-get task :wait-deadline))))
            (should (= before (funcall paused-events t1)))))
        (fleet-core-external-job store :runtime-id rt1 :job-id jid :state "unknown")
        (should (equal "paused" (plist-get (fleet-core-task-status store :runtime-id rt1 :phase "paused" :detail "waiting: CI" :wait (list :reason "CI" :deadline soon :job-id jid)) :phase)))
        (fleet-core-task-status store :runtime-id rt1 :phase "working" :detail "checking")
        ;; an id no job was registered under is not Fleet's to judge: the wait proceeds as declared
        (should (equal "paused" (plist-get (fleet-core-task-status store :runtime-id rt1 :phase "paused" :detail "waiting: x" :wait (list :reason "x" :deadline soon :job-id "not-registered")) :phase)))
        (fleet-core-task-status store :runtime-id rt1 :phase "working" :detail "checking")
        ;; another task's job (same fleet or another fleet) is refused before any write
        (fleet-core-external-job store :runtime-id rt1 :job-id jid :state "completed")
        (dolist (pair (list (cons rt2 t2) (cons rt3 t3)))
          (let* ((rt (car pair)) (tid (cdr pair))
                 (before (fleet-store-get store "tasks" tid))
                 (err (fleet-test-should-fail 'forbidden (fleet-core-task-status store :runtime-id rt :phase "paused" :detail "waiting: theirs" :wait (list :reason "theirs" :deadline soon :job-id jid)))))
            (should (equal jid (plist-get (fleet-error-evidence err) :job-id)))
            (should (equal before (fleet-store-get store "tasks" tid)))
            (should (= 0 (funcall paused-events tid)))))
        ;; deadline bound: refused with the maximum in evidence, nothing written; exactly the maximum is fine
        (let* ((before (fleet-store-get store "tasks" t1))
               (err (fleet-test-should-fail 'wait-deadline-too-far (fleet-core-task-status store :runtime-id rt1 :phase "paused" :detail "waiting: long" :wait (list :reason "long" :deadline (fleet-core-test-iso (+ 3600 120)))))))
          (should (eql 3600 (plist-get (fleet-error-evidence err) :max-sec)))
          (should (< 3600 (plist-get (fleet-error-evidence err) :requested-sec)))
          (should (equal before (fleet-store-get store "tasks" t1)))
          (should (equal "working" (plist-get (fleet-store-get store "tasks" t1) :phase))))
        (fleet-test-should-fail 'wait-deadline-too-far (fleet-core-task-status store :runtime-id rt1 :phase "paused" :detail "waiting: long" :wait (list :reason "long" :deadline "2999-01-01T00:00:00.000Z")))
        (should (equal "paused" (plist-get (fleet-core-task-status store :runtime-id rt1 :phase "paused" :detail "waiting: max" :wait (list :reason "max" :deadline (fleet-core-test-iso 3590))) :phase)))
        (fleet-core-task-status store :runtime-id rt1 :phase "working" :detail "checking")
        (let ((fleet-wait-deadline-max-sec 600))
          (fleet-test-should-fail 'wait-deadline-too-far (fleet-core-task-status store :runtime-id rt1 :phase "paused" :detail "waiting: 11" :wait (list :reason "11" :deadline (fleet-core-test-iso 660)))))
        ;; not a timestamp: refused (`date-to-time' would have read these as the year 2000)
        (dolist (bad '("garbage" "in 14 minutes" "2026-09-20" ""))
          (fleet-test-should-fail 'invalid-wait (fleet-core-task-status store :runtime-id rt1 :phase "paused" :detail "waiting: bad" :wait (list :reason "bad" :deadline bad))))
        (should (equal "working" (plist-get (fleet-store-get store "tasks" t1) :phase)))
        ;; a deadline already in the past is accepted and expires on the next tick
        (should (equal "paused" (plist-get (fleet-core-task-status store :runtime-id rt1 :phase "paused" :detail "waiting: past" :wait (list :reason "past" :deadline (fleet-core-test-iso -60))) :phase)))
        (should (= 1 (fleet-core-expire-waits store)))))))

(ert-deftest fleet-core-artifact-verification-bound-to-hash-and-revision ()
  (fleet-test-with-fakes
    (let* ((fid (fleet-core-test-fleet store))
           (task (fleet-core-test-study store fid)) (tid (plist-get task :id)))
      (fleet-core-test-start store tid)
      (let* ((rt (fleet-core-test-runtime store tid))
             (report (expand-file-name "report.md" (fleet-core-task-dir store task))))
        (fleet-core-task-status store :runtime-id rt :phase "done" :artifacts '((:kind "report" :rel-path "report.md")))
        (let ((art (fleet-store-query1 store "SELECT * FROM artifacts WHERE task_id = ?" tid)))
          ;; file gone since registration: verification refused, naming where it looked
          (delete-file report)
          (let ((err (fleet-test-should-fail 'artifact-missing (fleet-core-artifact-verify store :artifact-id (plist-get art :id) :actor "c" :accepted t))))
            (should (member report (plist-get (fleet-error-evidence err) :looked-at))))
          (should-not (fleet-core-task-verified-p store (fleet-store-get store "tasks" tid)))
          (fleet-test-write report "# Report\nfindings\n")
          (should (plist-get (fleet-core-artifact-verify store :artifact-id (plist-get art :id) :actor "c" :accepted t :criteria "complete") :verified))
          (should (fleet-core-task-verified-p store (fleet-store-get store "tasks" tid)))
          ;; changed contents invalidate
          (fleet-test-write report "# Report\nchanged after verification\n")
          (should-not (fleet-core-task-verified-p store (fleet-store-get store "tasks" tid))))))))

(ert-deftest fleet-core-directory-artifacts-verify-by-tree-digest ()
  "openclaw 2026-09-10: a rollback bundle registered as a directory could not be
verified (raw read error), so a fully successful task could not be torn down."
  (fleet-test-with-fakes
    (let* ((fid (fleet-core-test-fleet store))
           (task (fleet-core-test-study store fid)) (tid (plist-get task :id)))
      (fleet-core-test-start store tid)
      (let* ((rt (fleet-core-test-runtime store tid))
             (dir (fleet-core-task-dir store task))
             (bundle (expand-file-name "workspace/rollback-pre-deploy" dir)))
        (fleet-test-write (expand-file-name "report.md" dir) "# Report\n")
        (fleet-test-write (expand-file-name "live/a.py" bundle) "print(1)\n")
        (fleet-test-write (expand-file-name "target-sha256.before" bundle) "abc a.py\n")
        ;; An empty directory or a special file is refused at registration, with a code.
        (make-directory (expand-file-name "workspace/empty" dir) t)
        (fleet-test-should-fail 'artifact-empty (fleet-core-artifact-register store :runtime-id rt :kind "bundle" :rel-path "workspace/empty"))
        (when (zerop (call-process "mkfifo" nil nil nil (expand-file-name "workspace/pipe" dir)))
          (fleet-test-should-fail 'artifact-unreadable (fleet-core-artifact-register store :runtime-id rt :kind "bundle" :rel-path "workspace/pipe")))
        ;; A directory registers, verifies and gates teardown like a file.
        (let ((r (fleet-core-artifact-register store :runtime-id rt :kind "rollback-bundle" :rel-path "workspace/rollback-pre-deploy")))
          (fleet-core-task-status store :runtime-id rt :phase "done" :artifacts '((:kind "report" :rel-path "report.md")))
          (let ((report (fleet-store-query1 store "SELECT id FROM artifacts WHERE task_id = ? AND kind = 'report'" tid)))
            (should (plist-get (fleet-core-artifact-verify store :artifact-id (plist-get report :id) :actor "c" :accepted t) :verified))
            (should-not (fleet-core-task-verified-p store (fleet-store-get store "tasks" tid)))
            (let ((v (fleet-core-artifact-verify store :artifact-id (plist-get r :artifact-id) :actor "c" :accepted t)))
              (should (plist-get v :verified))
              (should (string= (plist-get v :hash) (fleet-paths-sha256-tree bundle))))
            (should (fleet-core-task-verified-p store (fleet-store-get store "tasks" tid)))
            ;; Any change under the tree after verification invalidates it.
            (fleet-test-write (expand-file-name "live/a.py" bundle) "print(2)\n")
            (should-not (fleet-core-task-verified-p store (fleet-store-get store "tasks" tid)))
            (fleet-test-write (expand-file-name "live/a.py" bundle) "print(1)\n")
            (should (fleet-core-task-verified-p store (fleet-store-get store "tasks" tid)))
            (fleet-test-write (expand-file-name "extra" bundle) "")
            (should-not (fleet-core-task-verified-p store (fleet-store-get store "tasks" tid)))
            ;; A tree emptied after verification is "changed", not an error.
            (delete-directory bundle t)
            (make-directory bundle)
            (should-not (fleet-core-task-verified-p store (fleet-store-get store "tasks" tid)))))))))

(ert-deftest fleet-core-artifact-paths-resolve-against-task-dir-and-workspace ()
  "openclaw 2026-09-10: an ops operator wrote seven deliverables under
workspace/ and registered them as bare names; verification looked at the task
root and refused `artifact-missing' for all of them, so a successful deploy
could not be torn down.  rel_path is relative to the task directory and the
`workspace/' prefix is the workspace; registration resolves, requires
existence and stores the canonical form; verification follows the same rule."
  (fleet-test-with-fakes
    (let* ((fid (fleet-core-test-fleet store))
           (task (fleet-core-test-study store fid)) (tid (plist-get task :id)))
      (fleet-core-test-start store tid)
      (let* ((task (fleet-store-get store "tasks" tid)) (rt (fleet-core-test-runtime store tid))
             (dir (fleet-core-task-dir store task)) (ws (plist-get task :workspace-path))
             (rel-of (lambda (aid) (plist-get (fleet-store-get store "artifacts" aid) :rel-path))))
        (should (equal ws (expand-file-name "workspace" dir)))
        (fleet-test-write (expand-file-name "validation.log" ws) "ok\n")
        (fleet-test-write (expand-file-name "rollback-pre-deploy/live-SKILL.md" ws) "old\n")
        ;; bare name found only in the workspace => stored canonically
        (let ((r (fleet-core-artifact-register store :runtime-id rt :kind "log" :rel-path "validation.log")))
          (should (equal "workspace/validation.log" (plist-get r :rel-path)))
          (should (equal "workspace/validation.log" (funcall rel-of (plist-get r :artifact-id))))
          ;; registering it again under either spelling is the same row
          (should (equal (plist-get r :artifact-id)
                         (plist-get (fleet-core-artifact-register store :runtime-id rt :kind "log" :rel-path "workspace/validation.log") :artifact-id)))
          (should (equal (plist-get r :artifact-id)
                         (plist-get (fleet-core-artifact-register store :runtime-id rt :kind "log" :rel-path "validation.log") :artifact-id))))
        ;; nested bare path, same rule; the task-dir report keeps its bare name
        (should (equal "workspace/rollback-pre-deploy/live-SKILL.md"
                       (plist-get (fleet-core-artifact-register store :runtime-id rt :kind "rollback" :rel-path "rollback-pre-deploy/live-SKILL.md") :rel-path)))
        (should (equal "report.md" (plist-get (fleet-core-artifact-register store :runtime-id rt :kind "report" :rel-path "report.md") :rel-path)))
        ;; a path that exists nowhere is refused at registration, naming both places
        (let ((err (fleet-test-should-fail 'artifact-missing (fleet-core-artifact-register store :runtime-id rt :kind "log" :rel-path "missing.log"))))
          (should (equal (list (expand-file-name "missing.log" dir) (expand-file-name "missing.log" ws))
                         (plist-get (fleet-error-evidence err) :looked-at))))
        (fleet-test-should-fail 'artifact-missing (fleet-core-task-status store :runtime-id rt :phase "working" :artifacts '((:kind "log" :rel-path "nope.log"))))
        (fleet-test-should-fail 'invalid-path (fleet-core-artifact-register store :runtime-id rt :kind "log" :rel-path "../escape"))
        ;; everything registered verifies, and gates the task like before
        (fleet-core-task-status store :runtime-id rt :phase "done")
        (dolist (a (fleet-store-query store "SELECT id FROM artifacts WHERE task_id = ?" tid))
          (should (plist-get (fleet-core-artifact-verify store :artifact-id (plist-get a :id) :actor "c" :accepted t) :verified)))
        (should (fleet-core-task-verified-p store (fleet-store-get store "tasks" tid)))
        ;; a row registered by the previous code with a bare name resolves through the same fallback
        (fleet-test-write (expand-file-name "legacy.txt" ws) "legacy\n")
        (fleet-store-transaction store
          (fleet-store-insert store "artifacts" (list :id "legacy-art" :task-id tid :kind "file" :rel-path "legacy.txt"
                                                      :created-at (fleet-paths-now) :updated-at (fleet-paths-now))))
        (should (plist-get (fleet-core-artifact-verify store :artifact-id "legacy-art" :actor "c" :accepted t) :verified))
        (should (fleet-core-task-verified-p store (fleet-store-get store "tasks" tid)))))))

(ert-deftest fleet-core-change-task-artifacts-reach-the-worktree ()
  "A change task's workspace is a worktree outside the task directory, so no
bare rel_path could ever name a file in it.  `workspace/<path>' does."
  (fleet-test-with-fakes
    (let* ((repo (fleet-git-test-repo "proj3"))
           (fid (fleet-core-test-fleet store "fl"))
           (task (fleet-core-create-task store fid :name "feat" :kind "change" :brief fleet-test-brief :repo repo :delivery "local-ready"))
           (tid (plist-get task :id)))
      (fleet-core-test-start store tid)
      (let* ((task (fleet-store-get store "tasks" tid)) (ws (plist-get task :workspace-path))
             (rt (fleet-core-test-runtime store tid)))
        (should-not (string-prefix-p (fleet-core-task-dir store task) ws))
        (fleet-git-test-git ws "config" "user.email" "t@e") (fleet-git-test-git ws "config" "user.name" "T")
        (fleet-git-test-commit ws "skills/x/SKILL.md" "# x\n" "add skill")
        (let ((r (fleet-core-artifact-register store :runtime-id rt :kind "skill" :rel-path "workspace/skills/x/SKILL.md")))
          (should (equal "workspace/skills/x/SKILL.md" (plist-get r :rel-path)))
          (should (equal (expand-file-name "skills/x/SKILL.md" ws) (fleet-core-artifact-file store task "workspace/skills/x/SKILL.md")))
          ;; a bare worktree path is found too and canonicalized
          (should (equal (plist-get r :artifact-id)
                         (plist-get (fleet-core-artifact-register store :runtime-id rt :kind "skill" :rel-path "skills/x/SKILL.md") :artifact-id)))
          (should (plist-get (fleet-core-artifact-verify store :artifact-id (plist-get r :artifact-id) :actor "c" :accepted t) :verified)))))))

(ert-deftest fleet-core-artifact-registration-is-idempotent-per-location ()
  "Rehearsal 1 bug I: the operator registered report.md twice (register tool,
then fleet_status :artifacts) and the commander had to verify two rows."
  (fleet-test-with-fakes
    (let* ((fid (fleet-core-test-fleet store))
           (task (fleet-core-test-study store fid)) (tid (plist-get task :id)))
      (fleet-core-test-start store tid)
      (let* ((rt (fleet-core-test-runtime store tid))
             (r1 (fleet-core-artifact-register store :runtime-id rt :kind "report" :rel-path "report.md" :description "first"))
             (r2 (fleet-core-artifact-register store :runtime-id rt :kind "report" :rel-path "report.md" :description "second, fuller")))
        (should (equal (plist-get r1 :artifact-id) (plist-get r2 :artifact-id)))
        (fleet-core-task-status store :runtime-id rt :phase "done" :artifacts '((:kind "report" :rel-path "report.md")))
        (should (= 1 (fleet-store-scalar store "SELECT COUNT(*) FROM artifacts WHERE task_id = ?" tid)))
        (should (equal "second, fuller" (plist-get (fleet-store-query1 store "SELECT description FROM artifacts WHERE task_id = ?" tid) :description)))
        ;; a different location is a different artifact
        (fleet-core-artifact-register store :runtime-id rt :kind "report" :external-ref "file:///elsewhere/report.md")
        (should (= 2 (fleet-store-scalar store "SELECT COUNT(*) FROM artifacts WHERE task_id = ?" tid)))))))

(ert-deftest fleet-core-external-job-updates-are-owned-by-the-registering-task ()
  "F04: an operator may update its own external job, but supplying another
task's (or another fleet's) job id is refused at the mutation boundary with no
partial write and no success event."
  (fleet-test-with-fakes
    (let* ((fid (fleet-core-test-fleet store "alpha"))
           (t1 (plist-get (fleet-core-test-study store fid "one") :id))
           (t2 (plist-get (fleet-core-test-study store fid "two") :id))
           (f2 (fleet-core-test-fleet store "beta"))
           (t3 (plist-get (fleet-core-test-study store f2 "three") :id)))
      (fleet-core-test-start store t1) (fleet-core-test-start store t2) (fleet-core-test-start store t3)
      (let* ((rt1 (fleet-core-test-runtime store t1)) (rt2 (fleet-core-test-runtime store t2)) (rt3 (fleet-core-test-runtime store t3))
             (jid (plist-get (fleet-core-external-job store :runtime-id rt1 :system "ci" :job-ref "run/1" :state "running" :deadline "2026-01-01T00:00:00Z") :job-id))
             (events (lambda () (fleet-store-scalar store "SELECT COUNT(*) FROM events WHERE kind = 'external-job'"))))
        (should (= 1 (funcall events)))
        ;; same task: update is allowed, keeps the recorded deadline and emits one event
        (should (equal jid (plist-get (fleet-core-external-job store :runtime-id rt1 :job-id jid :state "completed" :disposition "merged") :job-id)))
        (let ((row (fleet-store-get store "external_jobs" jid)))
          (should (equal "completed" (plist-get row :state)))
          (should (equal "merged" (plist-get row :disposition)))
          (should (equal "2026-01-01T00:00:00Z" (plist-get row :deadline)))
          (should (equal t1 (plist-get row :task-id))))
        (should (= 2 (funcall events)))
        ;; another task in the same fleet, and a task in another fleet, are refused before any write
        (let ((before (fleet-store-get store "external_jobs" jid)))
          (dolist (rt (list rt2 rt3))
            (let ((err (fleet-test-should-fail 'forbidden (fleet-core-external-job store :runtime-id rt :job-id jid :state "failed" :disposition "abandoned" :deadline "2030-01-01T00:00:00Z"))))
              (should (equal jid (plist-get (fleet-error-evidence err) :job-id)))))
          (should (equal before (fleet-store-get store "external_jobs" jid)))
          (should (= 2 (funcall events)))
          (should (= 0 (fleet-store-scalar store "SELECT COUNT(*) FROM events WHERE kind = 'external-job' AND task_id IN (?, ?)" t2 t3)))
          (should (= 1 (fleet-store-scalar store "SELECT COUNT(*) FROM external_jobs"))))
        ;; an unknown id from another task still registers a fresh job owned by the caller
        (let ((r (fleet-core-external-job store :runtime-id rt2 :job-id "own-choice" :system "ci" :job-ref "run/2" :state "running")))
          (should (equal "own-choice" (plist-get r :job-id)))
          (should (equal t2 (plist-get (fleet-store-get store "external_jobs" "own-choice") :task-id))))))))

(defun fleet-core-test-stop-runtime (store rt)
  "Stop runtime RT through the verified stop path; return its callback result."
  (let (done)
    (fleet-core-stop-runtime store rt :reason "test" :callback (lambda (r) (setq done r)))
    (fleet-test-wait-for (lambda () done) 10)))

(defun fleet-core-test-open-jobs (store fleet-ids)
  "Open (running/unknown) external jobs in FLEET-IDS, counted as `fleet-park' counts them."
  (apply #'fleet-store-scalar store
         (format "SELECT COUNT(*) FROM external_jobs WHERE fleet_id IN (%s) AND state IN ('running','unknown')"
                 (string-join (make-list (length fleet-ids) "?") ","))
         fleet-ids))

(defun fleet-core-test-task-jobs (store fleet-id task-id)
  "Ids of TASK-ID's `:external-jobs' in FLEET-ID's snapshot."
  (mapcar (lambda (j) (plist-get j :id))
          (plist-get (cl-find task-id (plist-get (car (plist-get (fleet-store-snapshot store fleet-id) :fleets)) :tasks)
                              :key (lambda (tk) (plist-get tk :id)) :test #'equal)
                     :external-jobs)))

(ert-deftest fleet-core-external-job-settle-closes-orphans-within-scope-only ()
  "A job left running by a task whose runtime is gone stayed open forever:
only the registering runtime could write it.  A commander may now settle it
\(own fleet, and a root its lieutenants'), or the owner anywhere, once no
runtime of that task is unproven-stopped.  Refusals change nothing and
append nothing; the same key replays; the event names actor and reason; the
job leaves the park count and the snapshot."
  (fleet-test-with-fakes
    (let* ((rid (fleet-core-test-fleet store "workshop"))
           (lid (plist-get (fleet-core-create-fleet store "frontend" :parent-id rid :charter "UI") :id))
           (sid (plist-get (fleet-core-create-fleet store "backend" :parent-id rid :charter "data") :id))
           (other (fleet-core-test-fleet store "other"))
           (root (fleet-core-actor-commander rid)) (lt (fleet-core-actor-commander lid)) (sib (fleet-core-actor-commander sid))
           (tl (plist-get (fleet-core-test-study store lid "nav") :id))
           (tr (plist-get (fleet-core-test-study store rid "core") :id))
           (ts (plist-get (fleet-core-test-study store sid "api") :id)))
      (fleet-core-test-start store tl) (fleet-core-test-start store tr) (fleet-core-test-start store ts)
      (let* ((rtl (fleet-core-test-runtime store tl)) (rtr (fleet-core-test-runtime store tr)) (rts (fleet-core-test-runtime store ts))
             (job (lambda (rt ref) (plist-get (fleet-core-external-job store :runtime-id rt :system "ci" :job-ref ref :state "running" :disposition "watching") :job-id)))
             (jl (funcall job rtl "run/nav")) (jr (funcall job rtr "run/core")) (js (funcall job rts "run/api"))
             (settles (lambda () (fleet-store-scalar store "SELECT COUNT(*) FROM events WHERE kind = 'external-job' AND payload LIKE '%settled-by%'")))
             (settle (lambda (actor fid jid &rest args)
                       (apply #'fleet-core-external-job-settle store :job-id jid :actor actor :actor-fleet-id fid
                              :actor-runtime-id (and fid (format "rt-%s" fid))
                              (append args (list :state "completed" :reason "CI page shows green"))))))
        (should (= 3 (fleet-core-test-open-jobs store (list rid lid sid))))
        ;; Argument refusals, before anything is looked up.
        (fleet-test-should-fail 'invalid-job (fleet-core-external-job-settle store :job-id jl :state "running" :reason "r" :actor root :actor-fleet-id rid))
        (fleet-test-should-fail 'invalid-job (fleet-core-external-job-settle store :job-id jl :state "abandoned" :reason "r" :actor root :actor-fleet-id rid))
        (fleet-test-should-fail 'invalid-request (fleet-core-external-job-settle store :job-id jl :state "failed" :reason "  " :actor root :actor-fleet-id rid))
        (fleet-test-should-fail 'no-such-job (fleet-core-external-job-settle store :job-id "nope" :state "failed" :reason "r" :actor root :actor-fleet-id rid))
        ;; Out of scope: an unrelated root, a lieutenant reaching its parent or sibling.
        (dolist (c (list (list (fleet-core-actor-commander other) other jl) (list lt lid jr) (list lt lid js) (list sib sid jl)))
          (let ((err (fleet-test-should-fail 'forbidden (funcall settle (nth 0 c) (nth 1 c) (nth 2 c)))))
            (should (equal (nth 2 c) (plist-get (fleet-error-evidence err) :job-id)))))
        ;; In scope but the registrant is live: it owns the job.
        (let* ((err (fleet-test-should-fail 'runtime-not-stopped (funcall settle root rid jl)))
               (ev (fleet-error-evidence err)))
          (should (equal tl (plist-get ev :task-id)))
          (should (equal (list (list :runtime-id rtl :lifecycle "ready")) (plist-get ev :runtimes))))
        (should (equal "running" (plist-get (fleet-store-get store "external_jobs" jl) :state)))
        (should (= 0 (funcall settles)))
        (should (equal (list jl) (fleet-core-test-task-jobs store lid tl)))
        ;; The registrant is stopped and its task closed (archived): the task is
        ;; gone from the snapshot's tasks, but its job is still listed open.
        (should (equal "stopped" (plist-get (fleet-core-test-stop-runtime store rtl) :lifecycle)))
        (fleet-core-close-task store tl :reason "operator gave up")
        (should-not (fleet-core-test-task-jobs store lid tl))
        (let ((open (plist-get (car (plist-get (fleet-core--compact-snapshot (fleet-store-snapshot store lid)) :fleets)) :open-external-jobs)))
          (should (equal (list (list :id jl :task-id tl :task "nav" :task-lifecycle "archived" :system "ci" :job-ref "run/nav" :state "running")) open)))
        ;; The root commander settles its lieutenant's orphan.
        (let ((r (funcall settle root rid jl :action-id "k1")))
          (should (eq t (plist-get r :ok)))
          (should (equal lid (plist-get r :fleet-id)))
          (should (equal "running" (plist-get r :previous-state)))
          (should (equal root (plist-get r :settled-by)))
          (let ((row (fleet-store-get store "external_jobs" jl)))
            (should (equal "completed" (plist-get row :state)))
            (should (equal (format "settled by %s: CI page shows green" root) (plist-get row :disposition)))
            (should (equal rtl (plist-get row :runtime-id))))
          (let* ((ev (fleet-store-query1 store "SELECT * FROM events WHERE id = ?" (plist-get r :event-id)))
                 (p (fleet-store-unjson (plist-get ev :payload))))
            (should (equal "external-job" (plist-get ev :kind)))
            (should (equal lid (plist-get ev :fleet-id)))
            (should (equal tl (plist-get ev :task-id)))
            (should (equal root (plist-get ev :actor)))
            (should (eql 0 (plist-get ev :actionable)))
            (should (equal jl (plist-get p :job-id)))
            (should (equal "completed" (plist-get p :state)))
            (should (equal "running" (plist-get p :previous-state)))
            (should (equal "CI page shows green" (plist-get p :reason)))
            (should (equal "watching" (plist-get p :previous-disposition)))
            (should (equal root (plist-get p :settled-by)))
            (should (equal rid (plist-get p :settled-by-fleet)))
            (should (equal (format "rt-%s" rid) (plist-get p :settled-by-runtime)))
            (should (equal rtl (plist-get p :registrant-runtime-id))))
          ;; Same key, same arguments: the recorded result, no second event.
          (let ((again (funcall settle root rid jl :action-id "k1")))
            (should (eq t (plist-get again :replayed)))
            (should (equal (plist-get r :event-id) (plist-get again :event-id))))
          (should (= 1 (funcall settles)))
          ;; Same key, other arguments; a fresh key on a terminal job: refused.
          (fleet-test-should-fail 'action-payload-mismatch
            (fleet-core-external-job-settle store :job-id jl :state "failed" :reason "changed my mind" :actor root :actor-fleet-id rid :action-id "k1"))
          (let ((err (fleet-test-should-fail 'job-terminal (funcall settle root rid jl :action-id "k2"))))
            (should (equal "completed" (plist-get (fleet-error-evidence err) :state))))
          (should (= 1 (funcall settles))))
        ;; It left the park count and the lieutenant's snapshot.
        (should (= 2 (fleet-core-test-open-jobs store (list rid lid sid))))
        (should-not (plist-get (car (plist-get (fleet-store-snapshot store lid) :fleets)) :open-external-jobs))
        (should (equal (list jr) (fleet-core-test-task-jobs store rid tr)))
        ;; A lieutenant settles its own fleet's job.
        (fleet-core-test-stop-runtime store rts)
        (should (equal sib (plist-get (funcall settle sib sid js) :settled-by)))
        (should (equal "completed" (plist-get (fleet-store-get store "external_jobs" js) :state)))
        ;; A retasked task's new runtime inherits its jobs: the registrant being
        ;; stopped is not enough, nor is a current runtime that is only `lost'.
        (fleet-test-wait-for (lambda () (null (fleet-eca-conn-turn (fleet-eca-conn rtr)))) 5)
        (fleet-core-task-status store :runtime-id rtr :phase "failed" :detail "gave up")
        (fleet-test-wait-op store (plist-get (fleet-core-retask store tr "Retry with a different approach, please." :note "retry") :operation-id))
        (should (equal "stopped" (plist-get (fleet-store-get store "runtimes" rtr) :lifecycle)))
        (fleet-core-test-start store tr)
        (let ((rtr2 (fleet-core-test-runtime store tr)))
          (should-not (equal rtr rtr2))
          (let ((err (fleet-test-should-fail 'runtime-not-stopped (funcall settle root rid jr))))
            (should (equal (list (list :runtime-id rtr2 :lifecycle "ready")) (plist-get (fleet-error-evidence err) :runtimes))))
          (fleet-store-transaction store
            (fleet-store-update store "runtimes" rtr2 (fleet-store-touch (list :lifecycle "lost"))))
          (fleet-test-should-fail 'runtime-not-stopped (funcall settle root rid jr))
          (should (equal "running" (plist-get (fleet-store-get store "external_jobs" jr) :state)))
          (should (= 2 (funcall settles)))
          ;; The owner, once the runtime is proven stopped: no fleet scope, recorded as human.
          (fleet-core-test-stop-runtime store rtr2)
          (let* ((r (fleet-core-external-job-settle store :job-id jr :state "cancelled" :reason "abandoned with the retask" :actor fleet-core-actor-human))
                 (ev (fleet-store-query1 store "SELECT * FROM events WHERE id = ?" (plist-get r :event-id)))
                 (p (fleet-store-unjson (plist-get ev :payload))))
            (should (equal "cancelled" (plist-get (fleet-store-get store "external_jobs" jr) :state)))
            (should (equal "settled by human: abandoned with the retask" (plist-get (fleet-store-get store "external_jobs" jr) :disposition)))
            (should (equal "human" (plist-get ev :actor)))
            (should (equal "human" (plist-get p :settled-by)))
            (should-not (plist-get p :settled-by-fleet))
            (should-not (plist-get ev :runtime-id))))
        (should (= 0 (fleet-core-test-open-jobs store (list rid lid sid))))
        (should (= 3 (funcall settles)))))))

(ert-deftest fleet-core-operator-roots-cover-task-dir-repo-and-worktree ()
  "Rehearsal 1 bug E: ECA forces approval for paths outside its workspace
roots, so the roots must cover the task dir (progress/report), the studied
repo, or the change worktree; commander roots must cover the fleet dir."
  (fleet-test-with-fakes
    (let* ((repo (fleet-git-test-repo "proj"))
           (fid (fleet-core-test-fleet store "fl"))
           (fleet (fleet-store-get store "fleets" fid))
           (study (fleet-core-create-task store fid :name "look" :kind "study" :brief fleet-test-brief :repo repo))
           (study-ws (expand-file-name "workspace" (fleet-core-task-dir store study))))
      ;; study: task dir (workspace nested inside is collapsed) + repo
      (should (equal (fleet-core-operator-roots store study study-ws)
                     (list (fleet-paths-canonical (fleet-core-task-dir store study)) (fleet-paths-canonical repo))))
      ;; no repo: task dir only
      (let ((plain (fleet-core-test-study store fid "plain")))
        (should (equal (fleet-core-operator-roots store plain (expand-file-name "workspace" (fleet-core-task-dir store plain)))
                       (list (fleet-paths-canonical (fleet-core-task-dir store plain))))))
      ;; change: task dir + worktree (the primary clone is NOT a root)
      (let* ((change (fleet-core-create-task store fid :name "feat" :kind "change" :brief fleet-test-brief :repo repo :delivery "local-ready"))
             (tid (plist-get change :id)))
        (should (equal (plist-get (fleet-core-test-start store tid) :state) "done"))
        (let* ((change (fleet-store-get store "tasks" tid))
               (roots (fleet-core-operator-roots store change (plist-get change :workspace-path))))
          (should (equal roots (list (fleet-paths-canonical (fleet-core-task-dir store change)) (plist-get change :workspace-path))))
          (should-not (member (fleet-paths-canonical repo) roots))
          ;; what the runtime was actually launched with
          (let ((ev (fleet-store-unjson (plist-get (fleet-store-get store "runtimes" (fleet-core-test-runtime store tid)) :launch-evidence))))
            (should (equal (append (plist-get ev :roots) nil) roots)))))
      ;; commander: the fleet directory
      (let ((op (fleet-core-start-commander store fid)))
        (fleet-test-wait-op store op)
        (let* ((cid (plist-get (fleet-store-get store "fleets" fid) :commander-runtime-id))
               (ev (fleet-store-unjson (plist-get (fleet-store-get store "runtimes" cid) :launch-evidence))))
          (should (equal (append (plist-get ev :roots) nil) (list (fleet-paths-canonical (plist-get fleet :artifact-root))))))))))

(ert-deftest fleet-core-change-task-creates-worktree-and-claims ()
  (fleet-test-with-fakes
    (let* ((repo (fleet-git-test-repo "proj"))
           (fid (fleet-core-test-fleet store "fl"))
           (task (fleet-core-create-task store fid :name "feature" :kind "change" :brief fleet-test-brief :repo repo :delivery "local-ready"))
           (tid (plist-get task :id))
           (op (fleet-core-test-start store tid)))
      (should (equal (plist-get op :state) "done"))
      (let ((task (fleet-store-get store "tasks" tid)))
        (should (equal (plist-get task :branch) "fleet/fl/feature"))
        (should (equal (plist-get task :base-ref) "main"))
        (should (equal (plist-get task :base-oid) (fleet-git-test-git repo "rev-parse" "main")))
        (should (fleet-paths-contains-p (fleet-paths-worktree-root) (plist-get task :workspace-path)))
        (should (file-directory-p (plist-get task :workspace-path)))
        (should (equal (plist-get task :workspace-ownership) "fleet"))
        (should (equal (plist-get task :repo-common-dir) (fleet-paths-canonical (expand-file-name ".git" repo))))
        ;; primary clone untouched
        (should (equal "main" (fleet-git-test-git repo "symbolic-ref" "--short" "HEAD")))
        (should (fleet-store-query1 store "SELECT * FROM resource_claims WHERE key = ? AND task_id = ?" (plist-get task :workspace-path) tid))
        ;; another task adopting the same worktree is refused by the claim
        (let ((t2 (fleet-core-create-task store fid :name "second" :kind "change" :brief fleet-test-brief :repo repo
                                          :workspace-mode 'adopt-worktree :adopt-path (plist-get task :workspace-path))))
          (let ((op2 (fleet-core-test-start store (plist-get t2 :id))))
            (should (equal (plist-get op2 :state) "failed"))
            (should (string-match-p "claimed" (plist-get op2 :error)))))))))

(ert-deftest fleet-core-park-stops-operators-and-holds-messages ()
  (fleet-test-with-fakes
    (let* ((fid (fleet-core-test-fleet store))
           (t1 (plist-get (fleet-core-test-study store fid "one") :id))
           (t2 (plist-get (fleet-core-test-study store fid "two") :id)))
      (fleet-core-test-start store t1)
      (fleet-core-test-start store t2)
      (fleet-core-task-status store :runtime-id (fleet-core-test-runtime store t2) :phase "done" :artifacts '((:kind "report" :rel-path "report.md")))
      ;; a queued operator message must be held, not lost
      (fleet-store-transaction store
        (fleet-store-insert store "messages" (list :id "m1" :sender "c" :fleet-id fid :task-id t1 :target-runtime-id (fleet-core-test-runtime store t1)
                                                   :origin "commander" :text "hi" :state "queued" :created-at (fleet-paths-now) :updated-at (fleet-paths-now))))
      (let ((op (fleet-core-park-fleet store fid)))
        (should (equal (plist-get (fleet-store-get store "fleets" fid) :lifecycle) "parking"))
        (fleet-test-should-fail 'fleet-not-active (fleet-core-test-study store fid "three"))
        (should (equal (plist-get (fleet-test-wait-op store op) :state) "done")))
      (should (equal (plist-get (fleet-store-get store "fleets" fid) :lifecycle) "parked"))
      (should (equal (plist-get (fleet-store-get store "tasks" t1) :lifecycle) "suspended"))
      (should (equal (plist-get (fleet-store-get store "tasks" t1) :detail) "paused by you; workspace retained"))
      ;; done phase preserved on suspension
      (should (equal (plist-get (fleet-store-get store "tasks" t2) :phase) "done"))
      (should (equal (plist-get (fleet-store-get store "messages" "m1") :state) "held"))
      (should (= 0 (fleet-store-scalar store "SELECT COUNT(*) FROM runtimes WHERE fleet_id = ? AND lifecycle NOT IN ('stopped')" fid)))
      ;; start refused while parked; resume re-queues held messages
      (fleet-test-should-fail 'fleet-not-active (fleet-core-start-task store t1))
      (fleet-core-resume-fleet store fid)
      (should (equal (plist-get (fleet-store-get store "messages" "m1") :state) "queued"))
      (should (equal (plist-get (fleet-core-test-start store t1) :state) "done")))))

(ert-deftest fleet-core-park-and-resume-cover-lieutenants-and-retire-refuses-them ()
  "Parking a root parks its lieutenants (operators stop, supervisors stay);
resume reactivates both; a lieutenant cannot be parked or resumed alone;
a root with lieutenants or open requests cannot be retired."
  (fleet-test-with-fakes
    (let* ((rid (fleet-core-test-fleet store "workshop"))
           (lid (plist-get (fleet-core-create-fleet store "frontend" :parent-id rid :charter "UI") :id))
           (root-task (plist-get (fleet-core-test-study store rid "audit") :id))
           (lt-task (plist-get (fleet-core-test-study store lid "nav") :id)))
      (fleet-test-wait-op store (fleet-core-start-commander store rid))
      (fleet-test-wait-op store (fleet-core-start-commander store lid))
      (fleet-core-test-start store root-task)
      (fleet-core-test-start store lt-task)
      (should (= 2 (fleet-store-scalar store "SELECT COUNT(*) FROM runtimes WHERE role = 'operator' AND lifecycle = 'ready'")))
      (let (result)
        (fleet-core-park-fleet store rid :callback (lambda (op) (setq result op)))
        (should (fleet-test-wait-for (lambda () result) 10))
        (should (equal (plist-get result :state) "done"))
        (should (equal (plist-get result :fleet-id) rid))
        (should (= 1 (length (plist-get result :lieutenants))))
        (should (equal (plist-get (car (plist-get result :lieutenants)) :fleet-id) lid)))
      (should (equal (plist-get (fleet-store-get store "fleets" rid) :lifecycle) "parked"))
      (should (equal (plist-get (fleet-store-get store "fleets" lid) :lifecycle) "parked"))
      (should (equal (plist-get (fleet-store-get store "tasks" lt-task) :lifecycle) "suspended"))
      (should (= 0 (fleet-store-scalar store "SELECT COUNT(*) FROM runtimes WHERE role = 'operator' AND lifecycle <> 'stopped'")))
      ;; Both supervisors are retained.
      (should (= 2 (fleet-store-scalar store "SELECT COUNT(*) FROM runtimes WHERE role = 'commander' AND lifecycle = 'ready'")))
      ;; The lieutenant cannot start operators while its root is parked, and cannot resume alone.
      (fleet-test-should-fail 'fleet-not-active (fleet-core-start-task store lt-task))
      (fleet-test-should-fail 'fleet-not-root (fleet-core-resume-fleet store lid))
      (should (equal (fleet-core-resume-fleet store rid) (list rid lid)))
      (should (equal (plist-get (fleet-store-get store "fleets" lid) :lifecycle) "active"))
      (should (equal (plist-get (fleet-core-test-start store lt-task) :state) "done"))
      ;; Retirement never recurses: even a root without tasks keeps its lieutenants.
      (fleet-test-should-fail 'fleet-not-empty (fleet-core-retire-fleet store rid))
      (let* ((bare (fleet-core-test-fleet store "bare"))
             (bare-lt (plist-get (fleet-core-create-fleet store "side" :parent-id bare :charter "x") :id))
             (err (fleet-test-should-fail 'fleet-not-empty (fleet-core-retire-fleet store bare))))
        (should (string-match-p "lieutenants" (fleet-error-message err)))
        (should (equal (plist-get (fleet-error-evidence err) :lieutenants) '("side")))
        ;; The lieutenant itself retires like any empty fleet; then the root can.
        (should (equal (plist-get (fleet-test-wait-op store (fleet-core-retire-fleet store bare-lt)) :state) "done"))
        (should (equal (plist-get (fleet-test-wait-op store (fleet-core-retire-fleet store bare)) :state) "done"))))))

(ert-deftest fleet-core-park-stays-parking-on-unknown-stop ()
  (fleet-test-with-fakes
    (let* ((fid (fleet-core-test-fleet store))
           (t1 (plist-get (fleet-core-test-study store fid) :id)))
      (fleet-core-test-start store t1)
      (setq fleet-test-fake-stop-verdict 'stop-unknown)
      (let ((op (fleet-test-wait-op store (fleet-core-park-fleet store fid))))
        (should (equal (plist-get op :state) "failed")))
      (should (equal (plist-get (fleet-store-get store "fleets" fid) :lifecycle) "parking"))
      (should (equal (plist-get (fleet-store-get store "runtimes" (fleet-core-test-runtime store t1)) :lifecycle) "stop-unknown"))
      ;; no replacement possible while unknown
      (fleet-test-should-fail 'fleet-not-active (fleet-core-start-task store t1)))))

(ert-deftest fleet-core-teardown-requires-verified-and-archives ()
  (fleet-test-with-fakes
    (let* ((fid (fleet-core-test-fleet store))
           (task (fleet-core-test-study store fid)) (tid (plist-get task :id)))
      (fleet-core-test-start store tid)
      (fleet-test-should-fail 'deliverable-unverified (fleet-core-teardown-task store tid))
      (let ((rt (fleet-core-test-runtime store tid)))
        (fleet-core-task-status store :runtime-id rt :phase "done" :artifacts '((:kind "report" :rel-path "report.md")))
        (fleet-test-should-fail 'deliverable-unverified (fleet-core-teardown-task store tid))
        (fleet-test-write (expand-file-name "report.md" (fleet-core-task-dir store task)) "# done\n")
        (fleet-core-artifact-verify store :artifact-id (plist-get (fleet-store-query1 store "SELECT id FROM artifacts WHERE task_id = ?" tid) :id) :actor "c" :accepted t)
        (let ((op (fleet-test-wait-op store (plist-get (fleet-core-teardown-task store tid) :operation-id))))
          (should (equal (plist-get op :state) "done")))
        (let ((task (fleet-store-get store "tasks" tid)))
          (should (equal (plist-get task :lifecycle) "archived"))
          ;; artifacts and files retained
          (should (file-exists-p (expand-file-name "report.md" (fleet-core-task-dir store task))))
          (should (equal (plist-get (fleet-store-get store "runtimes" rt) :lifecycle) "stopped"))
          (should (eql 1 (plist-get (fleet-store-get store "runtimes" rt) :credential-revoked))))
        ;; name reusable after archive
        (should (fleet-core-test-study store fid))))))

(defun fleet-core-test-verified-study (store fid &optional name)
  "Start a study NAME in FID, report it done and verify its report; return its id."
  (let* ((task (fleet-core-test-study store fid name)) (tid (plist-get task :id)))
    (fleet-core-test-start store tid)
    (fleet-core-task-status store :runtime-id (fleet-core-test-runtime store tid) :phase "done"
                            :artifacts '((:kind "report" :rel-path "report.md")))
    (fleet-core-artifact-verify store :artifact-id (plist-get (fleet-store-query1 store "SELECT id FROM artifacts WHERE task_id = ?" tid) :id)
                                :actor "c" :accepted t)
    tid))

(ert-deftest fleet-core-teardown-lost-runtime-skips-dead-turn-wait ()
  (fleet-test-with-fakes
    (let* ((fid (fleet-core-test-fleet store))
           (tid (fleet-core-test-verified-study store fid "lost-done"))
           (rt (fleet-core-test-runtime store tid))
           (conn (fleet-eca-conn rt)))
      (setf (fleet-eca-conn-turn conn) '(:message-id "dead-final-turn" :state running))
      (fleet-store-transaction store
        (fleet-store-update store "runtimes" rt (fleet-store-touch (list :lifecycle "lost"))))
      (fleet-core-test-simulate-process-death conn)
      (let ((original-run-with-timer (symbol-function 'run-with-timer))
            idle-wait-scheduled result op)
        ;; If broken, swallow the 2-second polling timer so the failing regression leaves no timer behind.
        (cl-letf (((symbol-function 'run-with-timer)
                   (lambda (seconds repeat function &rest args)
                     (if (= seconds 2)
                         (setq idle-wait-scheduled t)
                       (apply original-run-with-timer seconds repeat function args)))))
          (setq result (fleet-core-teardown-task store tid))
          (setq op (fleet-store-get store "operations" (plist-get result :operation-id)))
          (should (equal (plist-get op :step) "stopping-runtime"))
          (should-not idle-wait-scheduled)
          (setq op (fleet-test-wait-op store (plist-get result :operation-id)))
          (should (equal (plist-get op :state) "done"))
          (should (equal (plist-get (fleet-store-get store "tasks" tid) :lifecycle) "archived"))
          (should (equal (plist-get (fleet-store-get store "runtimes" rt) :lifecycle) "stopped")))))))

(defun fleet-core-test-open-request (store root-id lieutenant-id &optional subject)
  "Insert an open request from ROOT-ID to LIEUTENANT-ID (what fleet_delegate records); return its id."
  (let ((id (fleet-paths-uuid)) (now (fleet-paths-now)))
    (fleet-store-transaction store
      (fleet-store-insert store "requests" (list :id id :parent-fleet-id root-id :child-fleet-id lieutenant-id
                                                 :subject (or subject "outcome") :state "open" :created-at now :updated-at now)))
    id))

(defun fleet-core-test-mark-reported (store task request-id)
  "Record the `task-reported' event `fleet_report' writes for TASK's current result."
  (fleet-store-transaction store
    (fleet-store-append-event store :fleet-id (plist-get task :fleet-id) :task-id (plist-get task :id) :kind "task-reported"
                              :payload (list :request-id request-id :kind "progress" :brief-revision (plist-get task :brief-revision)
                                             :result-digest (fleet-store-task-result-digest
                                                             task (fleet-store-query store "SELECT id, verified, verified_hash FROM artifacts WHERE task_id = ?" (plist-get task :id)))))))

(defun fleet-core-test-owed-in-snapshot (store fleet-id task-id)
  "`:report-owed' of TASK-ID in FLEET-ID's store snapshot, the projection the dashboard renders."
  (plist-get (cl-find task-id (plist-get (car (plist-get (fleet-store-snapshot store fleet-id) :fleets)) :tasks)
                      :key (lambda (tk) (plist-get tk :id)) :test #'equal)
             :report-owed))

(ert-deftest fleet-core-teardown-refuses-an-unreported-verified-result-on-an-open-request ()
  "Fleet lieutenant 2026-09-23: a corrective study was verified at 10:00:04 and
archived at 10:00:06 while its parent request stayed open with no upstream
report until 11:11:47.  Teardown of a lieutenant's verified task, while the
lieutenant is party to an open request, is refused until a report names the
result; nothing is settled, stopped or archived by the refusal."
  (fleet-test-with-fakes
    (let* ((rid (fleet-core-test-fleet store "root"))
           (lid (plist-get (fleet-core-create-fleet store "fleet" :parent-id rid :charter "Fleet source") :id))
           (req (fleet-core-test-open-request store rid lid "diagnosis"))
           (tid (fleet-core-test-verified-study store lid "corrective")))
      (should (fleet-core-task-verified-p store (fleet-store-get store "tasks" tid)))
      ;; Visible before anyone attempts a teardown: the obligation is a projection of
      ;; persisted facts, not a side effect of a refusal.
      (should (equal (fleet-core-test-owed-in-snapshot store lid tid) (list req)))
      (should (= 0 (fleet-store-scalar store "SELECT COUNT(*) FROM operations WHERE task_id = ? AND kind = 'task-teardown'" tid)))
      ;; A report upstream that does not name the task (legacy shape) is not coverage.
      (fleet-store-transaction store
        (fleet-store-append-event store :fleet-id rid :kind "lieutenant-report" :actionable t
                                  :payload (list :lieutenant "fleet" :lieutenant-fleet-id lid :request-id req :kind "progress" :detail "working")))
      (let ((err (fleet-test-should-fail 'report-pending (fleet-core-teardown-task store tid))))
        (should (equal (plist-get (fleet-error-evidence err) :task-id) tid))
        (should (equal (plist-get (fleet-error-evidence err) :open-requests) (list req))))
      (let ((task (fleet-store-get store "tasks" tid)))
        (should (equal (plist-get task :lifecycle) "active"))
        (should (equal (plist-get task :phase) "done")))
      (should (= 0 (fleet-store-scalar store "SELECT COUNT(*) FROM operations WHERE task_id = ? AND kind = 'task-teardown'" tid)))
      (should (equal (plist-get (fleet-store-get store "requests" req) :state) "open"))
      (should (equal (fleet-core-test-owed-in-snapshot store lid tid) (list req)))
      ;; Once the report is persisted the debt clears and teardown proceeds; the request stays open.
      (fleet-core-test-mark-reported store (fleet-store-get store "tasks" tid) req)
      (should-not (fleet-core-test-owed-in-snapshot store lid tid))
      (should (equal (plist-get (fleet-test-wait-op store (plist-get (fleet-core-teardown-task store tid) :operation-id)) :state) "done"))
      (should (equal (plist-get (fleet-store-get store "requests" req) :state) "open"))
      ;; A root fleet's tasks and a lieutenant without open requests are not gated.
      (let ((root-task (fleet-core-test-verified-study store rid "root-study")))
        (should (equal (plist-get (fleet-test-wait-op store (plist-get (fleet-core-teardown-task store root-task) :operation-id)) :state) "done")))
      (let* ((idle (plist-get (fleet-core-create-fleet store "idle" :parent-id rid :charter "Nothing delegated") :id))
             (idle-task (fleet-core-test-verified-study store idle "side-work")))
        (should (equal (plist-get (fleet-test-wait-op store (plist-get (fleet-core-teardown-task store idle-task) :operation-id)) :state) "done"))))))

(defun fleet-core-test-admit-while-streaming (store tid)
  "Admit teardown of TID while its final response streams; return the operation id.
Teardown then waits for the observed turn end, which is cleared at once, so
the next step runs on the following timer tick."
  (let ((conn (fleet-eca-conn (fleet-core-test-runtime store tid))))
    (setf (fleet-eca-conn-turn conn) '(:message-id "final" :state running))
    (prog1 (plist-get (fleet-core-teardown-task store tid) :operation-id)
      (should (equal (plist-get (fleet-store-get store "tasks" tid) :lifecycle) "closing"))
      (setf (fleet-eca-conn-turn conn) nil))))

(ert-deftest fleet-core-teardown-rechecks-verification-and-report-after-the-runtime-stops ()
  "Admission and archive are separated by the wait for the final turn and the
runtime stop.  A request opened, or a deliverable changed, in between refuses
at the evidence step and leaves the task active.  Both early refusals used to
signal `no-catch' from the timer after refusing: the step was a plain `defun'
using `cl-return-from'."
  (fleet-test-with-fakes
    (let* ((rid (fleet-core-test-fleet store "root"))
           (lid (plist-get (fleet-core-create-fleet store "fleet" :parent-id rid :charter "Fleet source") :id))
           (escaped nil)
           (catcher (lambda (f &rest args) (condition-case e (apply f args) (no-catch (push e escaped))))))
      (advice-add 'fleet-core--teardown-evidence :around catcher)
      (unwind-protect
          (let* ((a (fleet-core-test-verified-study store lid "first"))
                 (op (fleet-core-test-admit-while-streaming store a)))
            (fleet-core-test-open-request store rid lid "arrived meanwhile")
            (let ((row (fleet-test-wait-op store op 15)))
              (should (equal (plist-get row :state) "failed"))
              (should (equal (plist-get row :error) "verified result not reported upstream")))
            (should (equal (plist-get (fleet-store-get store "tasks" a) :lifecycle) "active"))
            ;; The failed teardown leaves the obligation visible, and a report then lets a new one through.
            (let ((req (fleet-store-task-report-owed store (fleet-store-get store "tasks" a))))
              (should (= 1 (length req)))
              (should (equal (fleet-core-test-owed-in-snapshot store lid a) req))
              (fleet-core-test-mark-reported store (fleet-store-get store "tasks" a) (car req))
              (should-not (fleet-core-test-owed-in-snapshot store lid a))
              (should (equal (plist-get (fleet-test-wait-op store (plist-get (fleet-core-teardown-task store a) :operation-id)) :state) "done"))
              ;; A reported result whose file changes during the stop: the teardown fails on
              ;; verification, and only the re-verified (new) result owes a new report.
              (let* ((c (fleet-core-test-verified-study store lid "reported-then-changed"))
                     (file (expand-file-name "report.md" (fleet-core-task-dir store (fleet-store-get store "tasks" c)))))
                (fleet-core-test-mark-reported store (fleet-store-get store "tasks" c) (car req))
                (let ((op (fleet-core-test-admit-while-streaming store c)))
                  (fleet-test-write file "# edited after verification\n")
                  (let ((row (fleet-test-wait-op store op 15)))
                    (should (equal (plist-get row :state) "failed"))
                    (should (equal (plist-get row :error) "deliverables changed after verification"))))
                (should (equal (plist-get (fleet-store-get store "tasks" c) :lifecycle) "active"))
                (should-not (fleet-core-test-owed-in-snapshot store lid c))
                (fleet-core-artifact-verify store :artifact-id (plist-get (fleet-store-query1 store "SELECT id FROM artifacts WHERE task_id = ?" c) :id)
                                            :actor "c" :accepted t)
                (should (equal (fleet-core-test-owed-in-snapshot store lid c) req))
                (fleet-test-should-fail 'report-pending (fleet-core-teardown-task store c))))
            (let* ((b (fleet-core-test-verified-study store rid "changed"))
                   (op (fleet-core-test-admit-while-streaming store b)))
              (fleet-test-write (expand-file-name "report.md" (fleet-core-task-dir store (fleet-store-get store "tasks" b))) "# edited after verification\n")
              (let ((row (fleet-test-wait-op store op 15)))
                (should (equal (plist-get row :state) "failed"))
                (should (equal (plist-get row :error) "deliverables changed after verification")))
              (should (equal (plist-get (fleet-store-get store "tasks" b) :lifecycle) "active"))))
        (advice-remove 'fleet-core--teardown-evidence catcher))
      (should-not escaped))))

(ert-deftest fleet-core-teardown-change-task-refuses-dirty-then-retains-and-removes ()
  (fleet-test-with-fakes
    (let* ((repo (fleet-git-test-repo "proj2"))
           (fid (fleet-core-test-fleet store "fl"))
           (task (fleet-core-create-task store fid :name "feat" :kind "change" :brief fleet-test-brief :repo repo :delivery "local-ready"))
           (tid (plist-get task :id)))
      (fleet-core-test-start store tid)
      (let* ((task (fleet-store-get store "tasks" tid))
             (ws (plist-get task :workspace-path))
             (rt (fleet-core-test-runtime store tid)))
        (fleet-git-test-git ws "config" "user.email" "t@e") (fleet-git-test-git ws "config" "user.name" "T")
        (let ((tip (fleet-git-test-commit ws "work.txt" "w\n" "work")))
          (fleet-test-write (expand-file-name "scratch.txt" ws) "dirty\n")
          (fleet-core-task-status store :runtime-id rt :phase "done" :artifacts '((:kind "branch" :external-ref "fleet/fl/feat")))
          (fleet-core-artifact-verify store :artifact-id (plist-get (fleet-store-query1 store "SELECT id FROM artifacts WHERE task_id = ?" tid) :id) :actor "c" :accepted t)
          ;; dirty => refused with evidence, worktree retained, task back to active
          (let ((op (fleet-test-wait-op store (plist-get (fleet-core-teardown-task store tid) :operation-id) 30)))
            (should (equal (plist-get op :state) "failed"))
            (should (string-match-p "tracked/untracked/ignored" (plist-get op :error)))
            ;; openclaw 2026-09-10: "(0/2/0)" alone sent the commander into the
            ;; worktree to find two __pycache__ files; the refusal names them.
            (should (string-match-p "?? scratch.txt" (plist-get op :error)))
            (let ((ev (fleet-store-unjson (plist-get op :evidence))))
              (should (plist-get ev :evidence))
              (should (equal ["?? scratch.txt"] (plist-get (plist-get (plist-get ev :evidence) :status) :paths)))))
          (should (file-exists-p (expand-file-name "scratch.txt" ws)))
          (should (equal (plist-get (fleet-store-get store "tasks" tid) :lifecycle) "active"))
          ;; clean => retention ref created (local-ready), worktree removed natively, branch kept
          (delete-file (expand-file-name "scratch.txt" ws))
          (let ((op (fleet-test-wait-op store (plist-get (fleet-core-teardown-task store tid) :operation-id) 30)))
            (should (equal (plist-get op :state) "done"))
            (let ((ev (fleet-store-unjson (plist-get op :evidence))))
              (should (plist-get ev :worktree-removed))
              (should (equal (plist-get ev :branch-retained) "fleet/fl/feat"))))
          (should-not (file-exists-p ws))
          (should (equal tip (fleet-git-test-git repo "rev-parse" (format "refs/fleet/retained/%s" tid))))
          (should (equal tip (fleet-git-test-git repo "rev-parse" "fleet/fl/feat")))
          (should (equal (plist-get (fleet-store-get store "tasks" tid) :lifecycle) "archived"))
          (should (= 0 (fleet-store-scalar store "SELECT COUNT(*) FROM resource_claims WHERE task_id = ?" tid))))))))

(ert-deftest fleet-core-delivery-change-lets-teardown-judge-the-owner-s-contract ()
  "Live run 2026-09-17 (frev-skill): the owner switched from review-by-PR to
merging locally while the task was in flight.  Only the brief could follow,
the row kept remote-review, and teardown of the finished, locally merged task
refused until the commander pushed a branch nobody wanted.  The owner's word
now changes the contract itself, and a local mode is judged against the
local target."
  (fleet-test-with-fakes
    (let* ((repo (fleet-git-test-repo "hosted2"))
           (bare (expand-file-name "hosted2.git" fleet-development-root))
           (fid (fleet-core-test-fleet store "fl")))
      (fleet-git-test-git repo "init" "-q" "--bare" bare)
      (fleet-git-test-git repo "remote" "add" "origin" bare)
      (fleet-git-test-git repo "push" "-q" "-u" "origin" "main")
      (let* ((task (fleet-core-create-task store fid :name "feat" :kind "change" :brief fleet-test-brief :repo repo :delivery "remote-review"))
             (tid (plist-get task :id))
             (study (fleet-core-test-study store fid "s")))
        ;; the contract is the owner's: no approval, no change; studies have none
        (fleet-test-should-fail 'delivery-needs-approval (fleet-core-set-delivery store tid "integrated" :actor "c"))
        (fleet-test-should-fail 'invalid-task (fleet-core-set-delivery store (plist-get study :id) "integrated" :actor "c" :owner-approved t))
        (fleet-test-should-fail 'invalid-task (fleet-core-set-delivery store tid "by-carrier-pigeon" :actor "c" :owner-approved t))
        (fleet-core-test-start store tid)
        (let* ((task (fleet-store-get store "tasks" tid))
               (ws (plist-get task :workspace-path))
               (rt (fleet-core-test-runtime store tid)))
          (should (equal "origin" (plist-get task :remote)))
          (fleet-git-test-git ws "config" "user.email" "t@e") (fleet-git-test-git ws "config" "user.name" "T")
          (let ((tip (fleet-git-test-commit ws "work.txt" "w\n" "work")))
            ;; the owner merges locally; nothing is pushed
            (fleet-git-test-git repo "merge" "-q" "--ff-only" "fleet/fl/feat")
            (should (equal tip (fleet-git-test-git repo "rev-parse" "main")))
            (fleet-core-task-status store :runtime-id rt :phase "done" :artifacts '((:kind "branch" :external-ref "fleet/fl/feat")))
            (fleet-core-artifact-verify store :artifact-id (plist-get (fleet-store-query1 store "SELECT id FROM artifacts WHERE task_id = ?" tid) :id) :actor "c" :accepted t)
            ;; under remote-review the unpushed tip is refused, exactly as live
            (let ((op (fleet-test-wait-op store (plist-get (fleet-core-teardown-task store tid) :operation-id) 30)))
              (should (equal (plist-get op :state) "failed"))
              (should (string-match-p "delivery contract remote-review not satisfied" (plist-get op :error))))
            (should (equal (plist-get (fleet-store-get store "tasks" tid) :lifecycle) "active"))
            ;; the owner's word changes the contract on the done task; the remote is cleared
            (let ((row (fleet-core-set-delivery store tid "integrated" :actor "c" :owner-approved t :note "owner: merge locally, no PR")))
              (should (equal "integrated" (plist-get row :delivery-mode)))
              (should-not (plist-get row :remote))
              (should (equal "done" (plist-get row :phase))))
            (let ((ev (fleet-store-unjson (plist-get (fleet-store-query1 store "SELECT payload FROM events WHERE task_id = ? AND kind = 'task-delivery-changed'" tid) :payload))))
              (should (equal "remote-review" (plist-get ev :from)))
              (should (equal "integrated" (plist-get ev :to)))
              (should (eq t (plist-get ev :owner-approved))))
            ;; judged against local main, the merged tip is integrated by ancestry
            (let ((op (fleet-test-wait-op store (plist-get (fleet-core-teardown-task store tid) :operation-id) 30)))
              (should (equal (plist-get op :state) "done"))
              (should (eq t (plist-get (fleet-store-unjson (plist-get op :evidence)) :integrated-ancestry))))
            (should (equal (plist-get (fleet-store-get store "tasks" tid) :lifecycle) "archived"))
            ;; archived: the contract is history
            (fleet-test-should-fail 'task-closed (fleet-core-set-delivery store tid "local-ready" :actor "c" :owner-approved t))))
        ;; remote-review still needs a remote to promise
        (let* ((local (fleet-git-test-repo "local2"))
               (t2 (fleet-core-create-task store fid :name "loc" :kind "change" :brief fleet-test-brief :repo local)))
          (fleet-test-should-fail 'delivery-needs-remote (fleet-core-set-delivery store (plist-get t2 :id) "remote-review" :actor "c" :owner-approved t))
          (should (equal "local-ready" (plist-get (fleet-core-set-delivery store (plist-get t2 :id) "local-ready" :actor "c" :owner-approved t) :delivery-mode))))))))

(ert-deftest fleet-core-close-archives-what-teardown-never-admits ()
  "openclaw 2026-09-13: a failed task and unverifiable done tasks left a parked
fleet unretirable.  A human close archives them; it never stops or deletes."
  (fleet-test-with-fakes
    (let* ((fid (fleet-core-test-fleet store "stale"))
           (failed (plist-get (fleet-core-test-study store fid "failed1") :id))
           (done (plist-get (fleet-core-test-study store fid "done1") :id))
           (never (plist-get (fleet-core-test-study store fid "never-started") :id)))
      (fleet-core-test-start store failed)
      (fleet-core-test-start store done)
      (fleet-core-task-status store :runtime-id (fleet-core-test-runtime store failed) :phase "failed" :detail "gave up")
      ;; done, artifact registered but never verified => teardown refuses forever
      (fleet-core-task-status store :runtime-id (fleet-core-test-runtime store done) :phase "done" :artifacts '((:kind "report" :rel-path "report.md")))
      (fleet-test-should-fail 'deliverable-unverified (fleet-core-teardown-task store done))
      ;; a reason is mandatory; a live operator is refused
      (fleet-test-should-fail 'invalid-request (fleet-core-close-task store failed :reason " "))
      (fleet-test-should-fail 'runtime-not-stopped (fleet-core-close-task store failed :reason "abandon"))
      (should (equal (plist-get (fleet-store-get store "tasks" failed) :lifecycle) "active"))
      ;; parked => operators stopped, tasks suspended => closable
      (should (equal (plist-get (fleet-test-wait-op store (fleet-core-park-fleet store fid)) :state) "done"))
      (fleet-test-should-fail 'fleet-not-empty (fleet-core-retire-fleet store fid))
      (dolist (tid (list failed done never))
        (let* ((task (fleet-store-get store "tasks" tid))
               (r (fleet-core-close-task store tid :reason "project migrated; history stale" :expected-revision (plist-get task :entity-revision)))
               (op (fleet-store-get store "operations" (plist-get r :operation-id)))
               (after (fleet-store-get store "tasks" tid)))
          (should (equal (plist-get op :state) "done"))
          (should (equal (plist-get op :kind) "task-close"))
          (should (equal (plist-get after :lifecycle) "archived"))
          (should (string-match-p "closed: project migrated" (plist-get after :detail)))
          (should (= 1 (fleet-store-scalar store "SELECT COUNT(*) FROM events WHERE task_id = ? AND kind = 'task-closed'" tid)))
          (should (= 1 (fleet-store-scalar store "SELECT COUNT(*) FROM events WHERE task_id = ? AND kind = 'task-archived'" tid)))
          (should (= 0 (fleet-store-scalar store "SELECT COUNT(*) FROM resource_claims WHERE task_id = ?" tid)))
          ;; closing twice is refused; the archived row is untouched
          (fleet-test-should-fail 'task-closed (fleet-core-close-task store tid :reason "again"))))
      (let ((ev (fleet-store-unjson (plist-get (fleet-store-query1 store "SELECT payload FROM events WHERE task_id = ? AND kind = 'task-closed'" failed) :payload))))
        (should (equal (plist-get ev :phase) "failed"))
        (should (equal (plist-get ev :reason) "project migrated; history stale"))
        (should-not (plist-get ev :verified)))
      ;; files and runtimes retained; credentials revoked
      (should (file-exists-p (expand-file-name "report.md" (fleet-core-task-dir store (fleet-store-get store "tasks" done)))))
      (should (eql 1 (plist-get (fleet-store-get store "runtimes" (fleet-core-test-runtime store done)) :credential-revoked)))
      ;; and the fleet is now retirable
      (should (equal (plist-get (fleet-test-wait-op store (fleet-core-retire-fleet store fid)) :state) "done")))))

(ert-deftest fleet-core-close-change-task-requires-the-worktree-gone ()
  "Close never removes a worktree: present => refused (teardown's job); gone => archived, branch named."
  (fleet-test-with-fakes
    (let* ((repo (fleet-git-test-repo "proj3"))
           (fid (fleet-core-test-fleet store "fl3"))
           (tid (plist-get (fleet-core-create-task store fid :name "feat" :kind "change" :brief fleet-test-brief :repo repo :delivery "local-ready") :id)))
      (fleet-core-test-start store tid)
      (let* ((ws (plist-get (fleet-store-get store "tasks" tid) :workspace-path)))
        (fleet-core-task-status store :runtime-id (fleet-core-test-runtime store tid) :phase "failed" :detail "could not finish")
        (should (equal (plist-get (fleet-test-wait-op store (fleet-core-park-fleet store fid)) :state) "done"))
        (let ((err (fleet-test-should-fail 'worktree-present (fleet-core-close-task store tid :reason "abandon"))))
          (should (equal (plist-get (fleet-error-evidence err) :workspace) ws)))
        (should (file-directory-p ws))
        (should (equal (plist-get (fleet-store-get store "tasks" tid) :lifecycle) "suspended"))
        ;; the human removed it by hand (as happened on openclaw): now closable
        (fleet-git-test-git repo "worktree" "remove" "--force" ws)
        (should-not (file-directory-p ws))
        (fleet-core-close-task store tid :reason "abandoned; worktree removed by hand")
        (let ((ev (fleet-store-unjson (plist-get (fleet-store-query1 store "SELECT payload FROM events WHERE task_id = ? AND kind = 'task-closed'" tid) :payload))))
          (should (eq (plist-get ev :workspace-missing) t))
          (should (equal (plist-get ev :branch-retained) "fleet/fl3/feat")))
        (should (equal (plist-get (fleet-store-get store "tasks" tid) :lifecycle) "archived"))
        ;; the branch is still there: close deleted nothing
        (should (fleet-git-test-git repo "rev-parse" "--verify" "fleet/fl3/feat"))))))

(ert-deftest fleet-core-retire-refuses-nonempty-then-archives ()
  (fleet-test-with-fakes
    (let* ((fid (fleet-core-test-fleet store "gone"))
           (task (fleet-core-test-study store fid)) (tid (plist-get task :id))
           (root (plist-get (fleet-store-get store "fleets" fid) :artifact-root)))
      (fleet-test-should-fail 'fleet-not-empty (fleet-core-retire-fleet store fid))
      (fleet-core-test-start store tid)
      (fleet-core-task-status store :runtime-id (fleet-core-test-runtime store tid) :phase "done" :artifacts '((:kind "report" :rel-path "report.md")))
      (fleet-test-write (expand-file-name "report.md" (fleet-core-task-dir store task)) "r\n")
      (fleet-core-artifact-verify store :artifact-id (plist-get (fleet-store-query1 store "SELECT id FROM artifacts WHERE task_id = ?" tid) :id) :actor "c" :accepted t)
      (fleet-test-wait-op store (plist-get (fleet-core-teardown-task store tid) :operation-id))
      (let ((op (fleet-test-wait-op store (fleet-core-retire-fleet store fid))))
        (should (equal (plist-get op :state) "done")))
      (let ((fleet (fleet-store-get store "fleets" fid)))
        (should (equal (plist-get fleet :lifecycle) "archived"))
        (should-not (file-directory-p root))
        (should (file-directory-p (plist-get fleet :artifact-root)))
        (should (file-exists-p (expand-file-name (concat "tasks/" tid "/report.md") (plist-get fleet :artifact-root)))))
      ;; name reusable, history retained
      (should (fleet-core-create-fleet store "gone"))
      (should (> (fleet-store-scalar store "SELECT COUNT(*) FROM events WHERE fleet_id = ?" fid) 3)))))

(ert-deftest fleet-core-retire-resumes-after-rename-before-commit ()
  (fleet-test-with-fakes
    (let* ((fid (fleet-core-test-fleet store "half"))
           (fleet (fleet-store-get store "fleets" fid))
           (old (plist-get fleet :artifact-root)) (new (fleet-paths-fleet-archive-dir fid))
           (op (fleet-core-operation-begin store "fleet-retire" :fleet-id fid :intent (list :old-root old :new-root new))))
      (fleet-core-operation-step store op "renaming")
      (fleet-store-transaction store (fleet-store-update store "fleets" fid (list :lifecycle "retiring")))
      (make-directory (file-name-directory (directory-file-name new)) t)
      (rename-file old new)
      ;; crash here; new owner resumes from the journal
      (fleet-core-resume-operations store)
      (should (equal (plist-get (fleet-store-get store "fleets" fid) :lifecycle) "archived"))
      (should (equal (plist-get (fleet-store-get store "fleets" fid) :artifact-root) new))
      (should (equal (plist-get (fleet-store-get store "operations" op) :state) "done")))))

(ert-deftest fleet-core-reconcile-after-restart ()
  (fleet-test-with-fakes
    (let* ((fid (fleet-core-test-fleet store))
           (tid (plist-get (fleet-core-test-study store fid) :id)))
      (fleet-core-test-start store tid)
      ;; pretend Emacs restarted: connections gone, a start operation left running
      (clrhash fleet-eca--conns)
      (let ((stale-op (fleet-core-operation-begin store "task-start" :fleet-id fid :task-id tid)))
        (let (done)
          (fleet-core-reconcile-runtimes store (lambda (s) (setq done s)))
          (should (fleet-test-wait-for (lambda () done) 10))
          (should (= 1 (plist-get done :reconciled))))
        (should (equal (plist-get (fleet-store-get store "tasks" tid) :lifecycle) "suspended"))
        (should (equal (plist-get (fleet-store-get store "runtimes" (fleet-core-test-runtime store tid)) :lifecycle) "stopped"))
        (should (equal (plist-get (fleet-store-get store "operations" stale-op) :state) "failed"))
        ;; explicit resume is required; no automatic restart happened
        (should (= 1 (fleet-store-scalar store "SELECT COUNT(*) FROM runtimes WHERE task_id = ?" tid)))))))

(ert-deftest fleet-core-retask-requires-stopped-runtime-and-new-scope ()
  (fleet-test-with-fakes
    (let* ((fid (fleet-core-test-fleet store))
           (tid (plist-get (fleet-core-test-study store fid) :id)))
      ;; keep the boot turn open: an operator mid-turn is never yanked away
      (setq fleet-test-fake-turn 'busy)
      (fleet-core-test-start store tid)
      (fleet-test-should-fail 'runtime-busy (fleet-core-retask store tid "new scope that is long enough to count"))
      (fleet-test-fake-finish (fleet-eca-conn (fleet-core-test-runtime store tid)))
      (fleet-core-task-status store :runtime-id (fleet-core-test-runtime store tid) :phase "done" :artifacts '((:kind "report" :rel-path "report.md")))
      (fleet-test-wait-op store (fleet-core-park-fleet store fid))
      (fleet-core-resume-fleet store fid)
      (fleet-test-should-fail 'invalid-task (fleet-core-retask store tid ""))
      ;; stopped runtime: immediate, returns the task row
      (let ((task (fleet-core-retask store tid "Second scope: extend the report with benchmarks." :note "follow-up")))
        (should (= 2 (plist-get task :brief-revision)))
        (should (equal (plist-get task :lifecycle) "ready"))
        (should (null (plist-get task :phase)))))))

(ert-deftest fleet-core-retask-lost-runtime-clears-dead-turn-and-stops ()
  (fleet-test-with-fakes
    (let* ((fid (fleet-core-test-fleet store))
           (tid (plist-get (fleet-core-test-study store fid) :id)))
      (setq fleet-test-fake-turn 'busy)
      (fleet-core-test-start store tid)
      (let* ((rt (fleet-core-test-runtime store tid))
             (conn (fleet-eca-conn rt)))
        (should (fleet-eca-conn-turn conn))
        (fleet-core-task-status store :runtime-id rt :phase "failed" :detail "operator turn was interrupted")
        ;; Model the supervisor's durable loss fact, then deliver the process death.
        (fleet-store-transaction store
          (fleet-store-update store "runtimes" rt (fleet-store-touch (list :lifecycle "lost"))))
        (fleet-core-test-simulate-process-death conn)
        (should (eq (fleet-eca-conn-state conn) 'lost))
        (let ((result (fleet-core-retask store tid "Retry after the operator process died." :note "retry lost runtime")))
          (should-not (fleet-eca-conn-turn conn))
          (let ((op (fleet-test-wait-op store (plist-get result :operation-id))))
            (should (plist-get result :operation-id))
            (should (equal (plist-get op :kind) "task-retask"))
            (should (equal (plist-get op :state) "done"))))
        (should (equal (plist-get (fleet-store-get store "runtimes" rt) :lifecycle) "stopped"))
        (should (equal (plist-get (fleet-store-get store "tasks" tid) :lifecycle) "ready"))))))

(ert-deftest fleet-core-retask-failed-task-stops-idle-runtime-and-keeps-claims ()
  "openclaw incident (2026-09-10): a failed ops task with a live idle runtime
must be retaskable; the retask stops the runtime, the named resource claim
stays with the task, and a replacement task is refused with the holder."
  (fleet-test-with-fakes
    (let* ((fid (fleet-core-test-fleet store))
           (task (fleet-core-create-task store fid :name "prepare-clone" :kind "ops" :brief fleet-test-brief :resources '("openclaw-development-clone")))
           (tid (plist-get task :id)))
      (fleet-core-test-start store tid)
      (let ((rt (fleet-core-test-runtime store tid)))
        (fleet-test-wait-for (lambda () (null (fleet-eca-conn-turn (fleet-eca-conn rt)))) 5)
        (fleet-core-task-status store :runtime-id rt :phase "blocked" :detail "source is not a git root")
        (fleet-core-task-status store :runtime-id rt :phase "failed" :detail "ending at owner's request")
        ;; the runtime is alive by design after a terminal status
        (should (equal (plist-get (fleet-store-get store "runtimes" rt) :lifecycle) "ready"))
        ;; a replacement task for the same resource is a structured refusal naming the holder, not a SQL error
        (let ((err (fleet-test-should-fail 'resource-claimed
                     (fleet-core-create-task store fid :name "prepare-clone-2" :kind "ops" :brief fleet-test-brief :resources '("openclaw-development-clone")))))
          (should (equal (plist-get (fleet-error-evidence err) :task-id) tid))
          (should (equal (plist-get (fleet-error-evidence err) :task-name) "prepare-clone")))
        ;; retask stops the idle runtime as an operation, then commits ready
        (let* ((r (fleet-core-retask store tid "Corrected scope: clone from the real OpenClaw repository root." :note "fix source"))
               (op (fleet-test-wait-op store (plist-get r :operation-id))))
          (should (plist-get r :operation-id))
          (should (equal (plist-get op :kind) "task-retask"))
          (should (equal (plist-get op :state) "done")))
        (let ((task (fleet-store-get store "tasks" tid)) (rt-row (fleet-store-get store "runtimes" rt)))
          (should (equal (plist-get rt-row :lifecycle) "stopped"))
          (should (eql 1 (plist-get rt-row :credential-revoked)))
          (should (equal (plist-get task :lifecycle) "ready"))
          (should (null (plist-get task :phase)))
          (should (= 2 (plist-get task :brief-revision))))
        ;; the commander is woken to start the task again
        (should (cl-some (lambda (r) (equal (plist-get r :kind) "task-retasked")) (fleet-store-pending-receipts store fid)))
        ;; claims stayed with the task; a fresh start reuses them
        (should (= 1 (fleet-store-scalar store "SELECT COUNT(*) FROM resource_claims WHERE key = ? AND task_id = ?" "openclaw-development-clone" tid)))
        (should (equal (plist-get (fleet-core-test-start store tid) :state) "done"))
        (should-not (equal (fleet-core-test-runtime store tid) rt))
        (should (equal (plist-get (fleet-store-get store "tasks" tid) :phase) "working"))))))

(ert-deftest fleet-core-retask-changes-model-and-variant-for-next-operator ()
  "A struggling operator can be replaced in place by a stronger model/variant:
retask carries the selection, the next start launches on it, and the
workspace/brief/progress carry over.  Unknown models are refused before
anything is stopped; \"default\" returns to the configured default."
  (fleet-test-with-fakes
    (let* ((fid (fleet-core-test-fleet store))
           (tid (plist-get (fleet-core-test-study store fid) :id))
           (fleet-operator-model nil) (fleet-operator-variant nil))
      (fleet-store-record-eca-catalog store :models '("fake/model" "fake/other") :default-model "fake/model" :variants '("low" "high"))
      (fleet-core-test-start store tid)
      (let ((rt1 (fleet-core-test-runtime store tid)))
        (should (equal (plist-get (fleet-store-get store "runtimes" rt1) :model) "fake/model"))
        (fleet-test-wait-for (lambda () (null (fleet-eca-conn-turn (fleet-eca-conn rt1)))) 5)
        (fleet-core-task-status store :runtime-id rt1 :phase "failed" :detail "cannot make progress")
        ;; refused up front: nothing stopped, nothing written
        (fleet-test-should-fail 'unknown-model (fleet-core-retask store tid "" :model "nope/model"))
        (should (equal (plist-get (fleet-store-get store "runtimes" rt1) :lifecycle) "ready"))
        (should (= 0 (fleet-store-scalar store "SELECT COUNT(*) FROM operations WHERE task_id = ? AND kind = 'task-retask'" tid)))
        ;; blank text with only a selection change is fine on a task that is not done
        (let ((op (fleet-test-wait-op store (plist-get (fleet-core-retask store tid "" :model "fake/other" :variant "high" :note "stronger model") :operation-id))))
          (should (equal (plist-get op :state) "done")))
        (let ((task (fleet-store-get store "tasks" tid)))
          (should (equal (plist-get task :lifecycle) "ready"))
          (should (equal (plist-get task :model) "fake/other"))
          (should (equal (plist-get task :variant) "high"))
          (should (= 1 (plist-get task :brief-revision))))
        (let ((ev (fleet-store-unjson (plist-get (fleet-store-query1 store "SELECT payload FROM events WHERE task_id = ? AND kind = 'task-retasked' ORDER BY created_at DESC LIMIT 1" tid) :payload))))
          (should (equal (plist-get ev :model) "fake/other"))
          (should (equal (plist-get ev :variant) "high"))
          (should (eq (plist-get ev :selection-changed) t)))
        ;; the next operator runs on the new selection, same task
        (should (equal (plist-get (fleet-core-test-start store tid) :state) "done"))
        (let ((rt2 (fleet-store-get store "runtimes" (fleet-core-test-runtime store tid))))
          (should-not (equal (plist-get rt2 :id) rt1))
          (should (equal (plist-get rt2 :model) "fake/other"))
          (should (equal (plist-get rt2 :variant) "high")))
        ;; a retask without a selection keeps it; "default" clears it
        (let ((rt2 (fleet-core-test-runtime store tid)))
          (fleet-test-wait-for (lambda () (null (fleet-eca-conn-turn (fleet-eca-conn rt2)))) 5)
          (fleet-core-task-status store :runtime-id rt2 :phase "failed" :detail "still stuck")
          (fleet-test-wait-op store (plist-get (fleet-core-retask store tid "Narrower scope: only the parser module, please." :note "narrow") :operation-id))
          (should (equal (plist-get (fleet-store-get store "tasks" tid) :model) "fake/other"))
          (should (= 2 (plist-get (fleet-store-get store "tasks" tid) :brief-revision)))
          (let ((task (fleet-core-retask store tid "" :model "default" :variant "default")))
            (should (null (plist-get task :model)))
            (should (null (plist-get task :variant)))))))))

(ert-deftest fleet-core-retask-unproven-stop-leaves-task-unchanged ()
  (fleet-test-with-fakes
    (let* ((fid (fleet-core-test-fleet store))
           (tid (plist-get (fleet-core-test-study store fid) :id)))
      (fleet-core-test-start store tid)
      (let ((rt (fleet-core-test-runtime store tid)))
        (fleet-test-wait-for (lambda () (null (fleet-eca-conn-turn (fleet-eca-conn rt)))) 5)
        (fleet-core-task-status store :runtime-id rt :phase "failed" :detail "gave up")
        (setq fleet-test-fake-stop-verdict 'stop-unknown)
        (let ((op (fleet-test-wait-op store (plist-get (fleet-core-retask store tid "Retry with a different approach, please." :note "retry") :operation-id))))
          (should (equal (plist-get op :state) "failed"))
          (should (string-match-p "stop not proven" (plist-get op :error))))
        (let ((task (fleet-store-get store "tasks" tid)))
          (should (equal (plist-get task :lifecycle) "active"))
          (should (equal (plist-get task :phase) "failed"))
          (should (= 1 (plist-get task :brief-revision))))
        (should (equal (plist-get (fleet-store-get store "runtimes" rt) :lifecycle) "stop-unknown"))
        ;; an unproven stop is not silently retried: retask stays refused until reconciliation
        (fleet-test-should-fail 'runtime-not-stopped (fleet-core-retask store tid "Retry again with the same scope text here."))))))

;; A doctrine regression, not mechanical enforcement.  Fleet cannot stop an operator
;; from parking on a child session that will never write its job row (design note 22:
;; while the registering runtime lives, its `fleet_external_job' is the only writer of
;; its `external_jobs' row; settling waits for that runtime to be gone), so the canonical prompts
;; have to carry the rule.  The matches are short distinctive phrases, not paragraphs, so
;; ordinary editing of the prompts does not break this test.
(ert-deftest fleet-core-prompts-forbid-waiting-on-spawned-children ()
  (dolist (name '("operator" "ops"))
    (let ((text (fleet-core--prompt name))
          (case-fold-search t))
      ;; registering a job is bookkeeping and creates no completion path
      (should (string-match-p "bookkeeping" text))
      (should (string-match-p "completion path" text))
      ;; a spawned child's announcement is not one: never wait on it
      (should (string-match-p "ever[^.]*fleet_wait[^.]*child" text))
      ;; collect in the same turn, then mark the job terminal yourself
      (should (string-match-p "\\(collect[^.]*same\\** turn\\|same\\** turn[^.]*collect\\)" text))
      (should (string-match-p "fleet_external_job" text))
      (should (string-match-p "mark[^.]* the \\(job\\|row\\)[^.]*terminal" text))
      ;; and when nothing can collect it, `blocked' rather than a silent park
      (should (string-match-p "\\(publish\\|report\\)[^.]*blocked" text))))
  ;; the prohibition is scoped: a wait something really does update is still doctrine
  (should (string-match-p "condition wait" (fleet-core--prompt "operator"))))

;; Doctrine regression for design note 25: nobody watches by being woken.
(ert-deftest fleet-core-prompts-teach-condition-waits-and-no-relay ()
  (let ((case-fold-search t))
    (let ((op (fleet-core--prompt "operator")))
      (should (string-match-p "never poll" op))
      (should (string-match-p "fleet_wait[^.]*probe" op))
      (should (string-match-p "exits 0 when the[ \n]+condition holds and 1 when it does not" op))
      (should (string-match-p "at the horizon, stop waiting" op))
      (should (string-match-p "never your own job row" op))
      (should (string-match-p "60-minute cap[^.]*;[ \n]+at its deadline Fleet wakes you, not your[ \n]+supervisor" op))
      (should-not (string-match-p "watchdog" op)))
    (should (string-match-p "condition wait with a probe and a horizon" (fleet-core--prompt "ops")))
    (let ((cmd (fleet-core--prompt "commander")))
      (should (string-match-p "never watch anything by being woken" cmd))
      (should (string-match-p "go to the operator, not to you" cmd)))
    (should (string-match-p "do not relay wait deadlines" (fleet-core--prompt "lieutenant")))))

;; Also a doctrine regression: the boot payload warns about an oversized
;; `context.md' but only the prompt teaches the convention that avoids it.
(ert-deftest fleet-core-commander-prompt-teaches-progressive-disclosure ()
  (let ((text (fleet-core--prompt "commander"))
        (case-fold-search t))
    ;; an index, rewritten rather than appended, with detail behind pointers
    (should (string-match-p "index of the current working set" text))
    (should (string-match-p "rewrite it rather than appending" text))
    (should (string-match-p "commander/context/" text))
    (should (string-match-p "commander/archive/" text))
    (should (string-match-p "path plus why and when to read it" text))
    ;; one compact pointer example
    (should (string-match-p "^`- commander/context/[^`]+ — [^`]+`$" text)))
  ;; the lieutenant overlay speaks of the same file and stays coherent
  (should (string-match-p "rewritten, not appended" (fleet-core--prompt "lieutenant"))))

;; Doctrine regression for the 2026-09-23 reporting gap.  Source enforces what it
;; can see — `task_ids' names verified results only, teardown checks the durable
;; report — but it cannot judge a report's text, so the prompt must carry the rest:
;; early results and blockers go up at once, factual and labelled unverified,
;; without `task_ids', and no progress report settles anything.
(ert-deftest fleet-core-lieutenant-prompt-reports-unverified-results-early-without-task-ids ()
  (let ((text (fleet-core--prompt "lieutenant"))
        (case-fold-search t))
    ;; results, blockers and holds are milestones reported as they happen
    (should (string-match-p "result\\** as soon[ \n]+as the operator reports done, before you have verified it" text))
    (should (string-match-p "blocker\\**, failure or decision" text))
    ;; early progress: factual, labelled unverified, no task_ids, no success claims
    (should (string-match-p "Early progress is factual and unverified" text))
    (should (string-match-p "with \\*\\*no `task_ids`\\*\\*" text))
    (should (string-match-p "not yet verified" text))
    (should (string-match-p "Never[ \n]+claim success you have not verified" text))
    ;; no auto-settlement of multi-task or partial requests
    (should (string-match-p "never settle a request on one task's result" text))
    ;; task_ids is the verified gate, then teardown without waiting on the root
    (should (string-match-p "`task_ids` names verified results only" text))
    (should (string-match-p "does not wait[ \n]+for the commander to read, acknowledge, verify or answer" text))
    (should (string-match-p "report-owed" text)))
  ;; the tool schema says the same to every runtime
  (let* ((tools (append (plist-get (fleet-store-unjson (fleet-paths-read-file (fleet-paths-schema-file "tools-v1.json"))) :tools) nil))
         (report (plist-get (cl-find "fleet_report" tools :key (lambda (tl) (plist-get tl :name)) :test #'equal) :description)))
    (should (string-match-p "before verification: text only, labelled unverified, no task_ids" report))
    (should (string-match-p "task_ids names verified results only" report))
    (should (string-match-p "progress never settles the request" report))))

(provide 'fleet-core-tests)
;;; fleet-core-tests.el ends here
