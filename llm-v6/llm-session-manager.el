;;; llm-session-manager.el --- Multi-session LLM interaction tool for Emacs -*- lexical-binding: t; -*-
;;
;; Version: 6
;; Description: A tool to manage multiple LLM chat sessions within Emacs,
;;              supporting xAI, OpenAI, Anthropic, and a local Qwen server.
;;
;;; Commentary:
;; llm-v6. One program, four vendor endpoints. Sessions, sets, and a
;; stage matrix: stages are columns, pipes are rows, workflow left to
;; right. Optional emitter preprocesses the seed; optional collector
;; reduces last-stage row outputs. Keys load from llm-keys.el.
;;
;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'json)
(require 'request)

;; Keys live in llm-keys.el (not this file). Each POST passes its own timeout.
(defvar llm-api-keys)

;; Hardcoded API endpoints
(defconst llm-api-endpoints
  '(("grok" . "https://api.x.ai/v1/chat/completions")
    ("chatgpt" . "https://api.openai.com/v1/chat/completions")
    ("claude" . "https://api.anthropic.com/v1/messages")
    ("qwen" . "http://192.168.1.20:8080/v1/chat/completions"))
  "Hardcoded API endpoints for each vendor type.")

;; Hardcoded default models
(defconst llm-default-models
  '(("grok" . "grok-4.7")
    ("chatgpt" . "gpt-6.2-sol")
    ("claude" . "claude-opus-5-5")
    ("qwen" . "qwen4"))
  "Hardcoded default models for each vendor type.
Qwen uses the same chat-completions request as Grok and ChatGPT.")

;; Hardcoded Anthropic version
(defconst llm-anthropic-version "2023-06-01"
  "Hardcoded API version for Anthropic.")

;; Hardcoded output cap per request
(defconst llm-max-output-tokens 64000
  "Output cap per request, including reasoning tokens.
Claude uses max_tokens. Grok, ChatGPT, and Qwen use max_completion_tokens.")

;; Global objects
(defvar llm-master-set-buffer "*Master Set*"
  "Buffer name for the master set of active session names.")
(defvar llm-session-cursor nil
  "Current session name selected for single-session operations.")
(defvar llm-set-cursor "*Master Set*"
  "Current buffer name containing a list of session names for multi-session ops.")
(defvar llm-log-buffer "*Log Buffer*"
  "Buffer name for logging operations and errors.")
(defvar llm-session-metadata nil
  "Alist mapping session names to metadata (type, model, directory).")
(defvar llm-session-history nil
  "Alist of session name to standing turns, each (question . response).
Pipeline runs read this and do not append to it. Direct sends are the
only writers: `llm-send-buffer-to-current-session' and a successful
`llm-send-buffer-to-set'.")
(defvar llm-emitter-cursor nil
  "Cursor pointing to the session that will preprocess the input.")
(defvar llm-collector-cursor nil
  "Cursor pointing to the session that will collect outputs from the final stage.")
(defvar llm-stage-cursor nil
  "Cursor pointing to the buffer that will contain the list of sets (stages).")

;; Initialize global buffers
(defun llm-init-globals ()
  "Initialize global buffers and variables if not already set."
  (unless (get-buffer llm-master-set-buffer)
    (with-current-buffer (get-buffer-create llm-master-set-buffer)
      (erase-buffer)))
  (unless (get-buffer llm-log-buffer)
    (with-current-buffer (get-buffer-create llm-log-buffer)
      (erase-buffer)))
  (unless llm-session-metadata
    (setq llm-session-metadata nil))
  (unless llm-session-history
    (setq llm-session-history nil)))

;; Logging utility
(defun llm-log (message)
  "Log MESSAGE with timestamp to *Log Buffer*."
  (with-current-buffer (get-buffer-create llm-log-buffer)
    (goto-char (point-max))
    (insert (format "%s | %s\n" (current-time-string) message))))

;; Session Management
(defun llm-create-session ()
  "Create a new session by prompting for details."
  (interactive)
  (llm-init-globals)
  (let* ((type (completing-read "Session type: " '("grok" "chatgpt" "claude" "qwen") nil t))
         (default-model (cdr (assoc type llm-default-models)))
         (model (read-string (format "Model (default: %s): " default-model) nil nil default-model))
         (default-name (format "%s-%s" type (make-temp-name "")))
         (name (read-string (format "Session name (default: %s): " default-name) nil nil default-name))
         (dir (read-directory-name "Working directory: " default-directory)))
    (if (member name (llm-get-master-set))
        (progn
          (llm-log (format "Error: Session %s already exists" name))
          (error "Session %s already exists" name))
      (with-current-buffer (get-buffer-create (format "*%s*" name))
        (erase-buffer)
        (insert (format "Session %s (%s, %s)\n\n" name type model)))
      (with-current-buffer (get-buffer-create llm-master-set-buffer)
        (goto-char (point-max))
        (insert (format "%s\n" name)))
      (push (cons name (list (cons 'type type) (cons 'model model) (cons 'directory dir)))
            llm-session-metadata)
      (push (cons name nil) llm-session-history)
      (when (null llm-session-cursor)
        (setq llm-session-cursor name))
      (llm-log (format "Created session %s (type: %s, model: %s)" name type model))
      (message "Created session %s" name))))

(defun llm-end-session ()
  "End a session, removing it from memory and master set."
  (interactive)
  (llm-init-globals)
  (let ((sessions (llm-get-master-set)))
    (if (null sessions)
        (progn
          (llm-log "Error: No active sessions to end")
          (error "No active sessions"))
      (let* ((name (completing-read "End session: " sessions nil t)))
        (when name
          (let ((buffer-name (format "*%s*" name)))
            (when (get-buffer buffer-name)
              (kill-buffer buffer-name)))
          (with-current-buffer (get-buffer-create llm-master-set-buffer)
            (erase-buffer)
            (dolist (s (remove name sessions))
              (insert (format "%s\n" s))))
          (setq llm-session-metadata (assoc-delete-all name llm-session-metadata))
          (setq llm-session-history (assoc-delete-all name llm-session-history))
          (when (equal llm-session-cursor name)
            (let ((remaining-sessions (llm-get-master-set)))
              (setq llm-session-cursor (if remaining-sessions (car remaining-sessions) nil))))
          (llm-log (format "Ended session %s" name))
          (message "Ended session %s" name))))))

(defun llm-select-session ()
  "Select a session to set as the current cursor."
  (interactive)
  (llm-init-globals)
  (if (null (llm-get-master-set))
      (progn
        (llm-log "Error: No active sessions to select")
        (error "No active sessions"))
    (let* ((name (completing-read "Select session: " (llm-get-master-set) nil t)))
      (setq llm-session-cursor name)
      (llm-log (format "Selected session %s" name))
      (message "Selected session %s" name))))

(defun llm-get-master-set ()
  "Return list of session names from *Master Set* buffer."
  (with-current-buffer (get-buffer-create llm-master-set-buffer)
    (split-string (buffer-string) "\n" t)))

(defun llm--append-user-message (messages text)
  "Add TEXT to MESSAGES as a user turn.
Join onto a trailing user turn so roles keep alternating."
  (if (and messages
           (equal (cdr (assoc 'role (car (last messages)))) "user"))
      (let* ((without-tail (butlast messages))
             (tail (car (last messages)))
             (previous (cdr (assoc 'content tail))))
        (append without-tail
                `(((role . "user")
                   (content . ,(concat previous "\n\n" text))))))
    (append messages `(((role . "user") (content . ,text))))))

(defun llm-build-messages (history new-input)
  "Return a message vector for HISTORY plus NEW-INPUT as the last user turn.
Empty assistant replies are omitted. Consecutive user texts are joined
with a blank line so Claude, Grok, and ChatGPT all see alternating roles."
  (let ((messages nil))
    (dolist (pair history)
      (let ((user-text (car pair))
            (assistant-text (cdr pair)))
        (when (and (stringp user-text) (not (string-empty-p user-text)))
          (setq messages (llm--append-user-message messages user-text)))
        (when (and (stringp assistant-text) (not (string-empty-p assistant-text)))
          (setq messages
                (append messages
                        `(((role . "assistant") (content . ,assistant-text))))))))
    (when (and (stringp new-input) (not (string-empty-p new-input)))
      (setq messages (llm--append-user-message messages new-input)))
    (vconcat messages)))

(defun llm--append-history (session-name input response)
  "Append one standing turn for SESSION-NAME.
Pipeline callers do not use this. A failed send must not call it."
  (setq llm-session-history
        (cons (cons session-name
                    (append (cdr (assoc session-name llm-session-history))
                            (list (cons input response))))
              (assoc-delete-all session-name llm-session-history))))

(defun llm--json-read ()
  "Read one JSON value from the current buffer as alists and vectors.
Return nil when the body is not JSON. The log line is the diagnosis;
callers still report the HTTP status."
  (goto-char (point-min))
  (condition-case err
      (let ((json-object-type 'alist)
            (json-array-type 'vector)
            (json-key-type 'symbol))
        (json-read))
    (error
     (llm-log (format "Response body was not JSON: %s" (error-message-string err)))
     nil)))

(defun llm--warn-truncation (type data session-name)
  "Log when DATA says the vendor stopped because the output cap was hit."
  (let ((who (or session-name type)))
    (cond
     ((equal type "claude")
      (when (equal (cdr (assoc 'stop_reason data)) "max_tokens")
        (llm-log (format "Warning: %s hit max_tokens" who))))
     (t
      (let* ((choices (cdr (assoc 'choices data)))
             (first (and (vectorp choices) (> (length choices) 0) (aref choices 0)))
             (reason (and first (cdr (assoc 'finish_reason first)))))
        (when (member reason '("length" "max_tokens"))
          (llm-log (format "Warning: %s finish_reason is %s" who reason))))))))

(defun llm--handle-response (session-name type output-buffer response)
  "Insert SESSION-NAME's reply into OUTPUT-BUFFER and the display buffer.
Return the response text, or signal. Does not update history."
  (let* ((data (request-response-data response))
         (status (request-response-status-code response))
         (error-thrown (request-response-error-thrown response))
         (error-detail (if error-thrown
                           (format "Error detail: %S" error-thrown)
                         (if (and status (>= status 200) (< status 300))
                             "No error"
                           (format "HTTP status: %s, Response: %S" status data)))))
    (if (and status (>= status 200) (< status 300) data)
        (let ((response-text (llm-extract-response-text type data session-name)))
          (if response-text
              (progn
                (with-current-buffer output-buffer
                  (insert response-text))
                (with-current-buffer (get-buffer-create (format "*%s*" session-name))
                  (goto-char (point-max))
                  (insert "\n--- Response ---\n")
                  (insert response-text)
                  (insert "\n")
                  (when (get-buffer-window (current-buffer))
                    (set-window-point (get-buffer-window (current-buffer)) (point-max))))
                (llm-log (format "Received response for %s" session-name))
                response-text)
            (llm-log (format "Error: Failed to extract response for %s. Data: %S" session-name data))
            (error "Failed to extract response for %s" session-name)))
      (llm-log (format "Error for %s: %s" session-name error-detail))
      (error "Failed to send to %s: %s" session-name error-detail))))

(defun llm-send-buffer-to-session (session-name input-buffer output-buffer)
  "Send INPUT-BUFFER to SESSION-NAME, including standing history.
Write the response to OUTPUT-BUFFER and the session display buffer.
Return the response text. Do not update `llm-session-history'."
  (llm-init-globals)
  (unless session-name
    (llm-log "Error: No session name provided to send function.")
    (error "No session name provided to send function."))
  (unless (member session-name (llm-get-master-set))
    (llm-log (format "Error: Session %s does not exist in Master Set." session-name))
    (error "Session %s does not exist in Master Set." session-name))
  (unless (boundp 'llm-api-keys)
    (llm-log "Error: llm-api-keys is unbound")
    (error "llm-api-keys is unbound. Evaluate llm-keys.el before sending."))

  (let* ((metadata (cdr (assoc session-name llm-session-metadata)))
         (type (cdr (assoc 'type metadata)))
         (model (cdr (assoc 'model metadata)))
         (endpoint (cdr (assoc type llm-api-endpoints)))
         (api-key (cdr (assoc type llm-api-keys)))
         (history (cdr (assoc session-name llm-session-history)))
         (input-content (with-current-buffer input-buffer (string-trim (buffer-string))))
         (messages (llm-build-messages history input-content))
         (request-data
          (json-encode
           (if (equal type "claude")
               `((model . ,model)
                 (max_tokens . ,llm-max-output-tokens)
                 (thinking . ((type . "adaptive")
                              (display . "summarized")))
                 (messages . ,messages))
             `((model . ,model)
               (max_completion_tokens . ,llm-max-output-tokens)
               (messages . ,messages)))))
         (headers
          (if (equal type "claude")
              `(("x-api-key" . ,api-key)
                ("Content-Type" . "application/json")
                ("anthropic-version" . ,llm-anthropic-version))
            `(("Authorization" . ,(format "Bearer %s" api-key))
              ("Content-Type" . "application/json")))))
    (unless (and type endpoint)
      (llm-log (format "Error: Session %s has unknown type %s" session-name type))
      (error "Session %s has unknown type %s" session-name type))
    (unless (and (stringp api-key) (not (string-empty-p api-key)))
      (llm-log (format "Error: No API key for session %s (type %s)" session-name type))
      (error "No API key for session %s (type %s)" session-name type))
    (llm-log (format "Sending to %s (type: %s, model: %s, endpoint: %s)"
                     session-name type model endpoint))
    (llm-set-processing-indicator session-name t)
    (unwind-protect
        (let ((response
               (condition-case err
                   (request endpoint
                     :type "POST"
                     :headers headers
                     :data request-data
                     :parser #'llm--json-read
                     :sync t
                     :timeout 300)
                 (error
                  (llm-log (format "Request failed for %s: %s"
                                   session-name (error-message-string err)))
                  (error "Failed to send to %s: %s"
                         session-name (error-message-string err))))))
          (llm--handle-response session-name type output-buffer response))
      (llm-set-processing-indicator session-name nil))))

(defun llm--ensure-session-directory (dir)
  "Create DIR when a session names one that does not exist yet."
  (cond
   ((or (null dir) (not (stringp dir)) (string-empty-p dir))
    (error "Session directory is missing"))
   ((file-directory-p dir) nil)
   (t (make-directory dir t))))

(defun llm--buffer-for-overwrite (name)
  "Return buffer NAME, signaling if it is visiting a file.
Setup must not erase a file-visiting buffer that shares a set or stage name."
  (let ((buffer (get-buffer-create name)))
    (when (buffer-local-value 'buffer-file-name buffer)
      (error "Refusing to erase file-visiting buffer %s" name))
    buffer))

(defun llm--require-known-session (session-name where)
  "Signal unless SESSION-NAME is in the master set and has metadata."
  (unless (member session-name (llm-get-master-set))
    (llm-log (format "Error: Session %s (%s) is not in the master set" session-name where))
    (error "Session %s (%s) is not in the master set" session-name where))
  (unless (assoc session-name llm-session-metadata)
    (llm-log (format "Error: Session %s (%s) has no metadata" session-name where))
    (error "Session %s (%s) has no metadata" session-name where)))

(defun llm--validate-cursors ()
  "Require the emitter and collector, when set, to be real sessions.
Runs before any vendor call in `llm-run-stage'."
  (when llm-emitter-cursor
    (llm--require-known-session llm-emitter-cursor "emitter"))
  (when llm-collector-cursor
    (llm--require-known-session llm-collector-cursor "collector")))

(defun llm--validate-stages (stages)
  "Check stage columns before any vendor call.
Return the session names of the first column. Signal if STAGES is empty,
a column buffer is missing, column lengths differ, or a name is not an
existing session."
  (when (null stages)
    (llm-log "Error: No stages defined in stage buffer")
    (error "No stages defined in stage buffer"))
  (let* ((columns
          (mapcar
           (lambda (stage-name)
             (let ((buffer (get-buffer stage-name)))
               (unless buffer
                 (llm-log (format "Error: Stage buffer %s does not exist" stage-name))
                 (error "Stage buffer %s does not exist" stage-name))
               (with-current-buffer buffer
                 (split-string (buffer-string) "\n" t))))
           stages))
         (width (length (car columns)))
         (first-name (car stages)))
    (when (zerop width)
      (llm-log (format "Error: Stage %s has no sessions" first-name))
      (error "Stage %s has no sessions" first-name))
    (cl-mapc
     (lambda (stage-name lines)
       (unless (= (length lines) width)
         (llm-log (format "Error: Stage %s has %d sessions; %s has %d"
                          stage-name (length lines) first-name width))
         (error "Stage %s has %d sessions; %s has %d"
                stage-name (length lines) first-name width))
       (dolist (session lines)
         (llm--require-known-session session (format "stage %s" stage-name))))
     stages columns)
    (car columns)))

(defun llm-dump-session-memory-to-file (session-name)
  "Dump SESSION-NAME's chat history to a file."
  (llm-init-globals)
  (unless (member session-name (llm-get-master-set))
    (llm-log (format "Error: Session %s does not exist" session-name))
    (error "Session %s does not exist" session-name))

  (let* ((metadata (cdr (assoc session-name llm-session-metadata)))
         (dir (cdr (assoc 'directory metadata)))
         (filename (format "%s-%s.dmp" session-name (format-time-string "%Y%m%d-%H%M%S")))
         (filepath (expand-file-name filename dir))
         (history (cdr (assoc session-name llm-session-history)))
         (temp-buffer (generate-new-buffer " *Temp Dump*")))

    (llm-log (format "Dumping history for %s: %S" session-name history))

    (if (null history)
        (progn
          (llm-log (format "No history to dump for %s" session-name))
          (kill-buffer temp-buffer)
          (message "No history to dump for %s" session-name))

      (with-current-buffer temp-buffer
        (let ((index 1))
          (dolist (pair history)
            (insert (format "=== User Question %d ===\n" index))
            (insert (car pair))
            (insert (format "\n\n=== LLM Response %d ===\n" index))
            (insert (if (and (cdr pair) (not (string-empty-p (cdr pair))))
                        (cdr pair)
                      "No response received or response is empty"))
            (insert "\n\n")
            (setq index (1+ index))))

        (llm-log (format "Created dump with %d history entries for %s"
                       (length history) session-name)))

      (condition-case err
          (progn
            (llm--ensure-session-directory dir)
            (with-current-buffer temp-buffer
              (write-region (point-min) (point-max) filepath nil 'quiet))
            (llm-log (format "Dumped memory for %s to %s" session-name filepath))
            (message "Dumped memory for %s to %s" session-name filepath))

        (file-error
         (llm-log (format "Error dumping %s to %s: %s" session-name filepath err))
         (error "Failed to dump %s to file: %s" session-name err)))

      (kill-buffer temp-buffer))))

(defun llm-write-session-buffer-to-file (session-name)
  "Write SESSION-NAME's display buffer to a file."
  (llm-init-globals)
  (unless (member session-name (llm-get-master-set))
    (llm-log (format "Error: Session %s does not exist" session-name))
    (error "Session %s does not exist" session-name))
  (let* ((metadata (cdr (assoc session-name llm-session-metadata)))
         (dir (cdr (assoc 'directory metadata)))
         (filename (format "%s-%s.out" session-name (format-time-string "%Y%m%d-%H%M%S")))
         (filepath (expand-file-name filename dir))
         (temp-buffer (generate-new-buffer " *Temp Write*")))
    (with-current-buffer temp-buffer
      (insert-buffer-substring (get-buffer (format "*%s*" session-name)))
      (condition-case err
          (progn
            (llm--ensure-session-directory dir)
            (write-region (point-min) (point-max) filepath nil 'quiet))
        (file-error
         (llm-log (format "Error writing %s to %s: %s" session-name filepath err))
         (kill-buffer temp-buffer)
         (error "Failed to write %s to file" session-name))))
    (kill-buffer temp-buffer)
    (llm-log (format "Wrote buffer for %s to %s" session-name filepath))
    (message "Wrote buffer for %s to %s" session-name filepath)))

(defun llm-select-set ()
  "Select a buffer containing a set of session names."
  (interactive)
  (llm-init-globals)
  (let* ((buffer-name (completing-read "Select set buffer: " (mapcar #'buffer-name (buffer-list)) nil t)))
    (setq llm-set-cursor buffer-name)
    (llm-log (format "Selected set buffer %s" buffer-name))
    (message "Selected set buffer %s" buffer-name)))

(defun llm-get-set-sessions ()
  "Return list of session names from the current set buffer."
  (with-current-buffer (get-buffer-create llm-set-cursor)
    (split-string (buffer-string) "\n" t)))

(defun llm-send-buffer-to-set ()
  "Send current buffer to all sessions in the current set."
  (interactive)
  (llm-init-globals)
  (let ((sessions (llm-get-set-sessions)))
    (if (null sessions)
        (progn
          (llm-log (format "Error: No sessions in set %s. Please ensure sessions exist or select a different set." llm-set-cursor))
          (error "No sessions in set %s. Please ensure sessions exist or select a different set." llm-set-cursor))
      (let ((valid-sessions (cl-remove-if-not (lambda (s) (member s (llm-get-master-set))) sessions))
            (input-content (with-current-buffer (current-buffer) (string-trim (buffer-string)))))
        (if (null valid-sessions)
            (progn
              (llm-log (format "Error: No valid sessions in set %s (none exist in Master Set)." llm-set-cursor))
              (error "No valid sessions in set %s (none exist in Master Set)." llm-set-cursor))
          (dolist (session valid-sessions)
            (llm-log (format "Sending to session %s from set %s" session llm-set-cursor))
            (let* ((temp-input-buffer (generate-new-buffer (format "*llm-input-%s*" session)))
                   (output-buffer (generate-new-buffer (format "*llm-output-%s*" session)))
                   (response-text))
              (unwind-protect
                  (progn
                    (with-current-buffer temp-input-buffer
                      (insert input-content))
                    (setq response-text
                          (llm-send-buffer-to-session session temp-input-buffer output-buffer))
                    (llm--append-history session input-content response-text))
                (when (buffer-live-p temp-input-buffer)
                  (kill-buffer temp-input-buffer))
                (when (buffer-live-p output-buffer)
                  (kill-buffer output-buffer))))))
          (llm-log (format "Sent buffer to valid sessions in set %s" llm-set-cursor))
          (message "Sent buffer to valid sessions in set %s" llm-set-cursor)))))

(defun llm-write-set-to-files ()
  "Write buffers of all sessions in the current set to files."
  (interactive)
  (llm-init-globals)
  (let ((sessions (llm-get-set-sessions)))
    (if (null sessions)
        (progn
          (llm-log (format "Error: No sessions in set %s" llm-set-cursor))
          (error "No sessions in set %s" llm-set-cursor))
      (dolist (session sessions)
        (when (member session (llm-get-master-set))
          (llm-write-session-buffer-to-file session)))
      (llm-log (format "Wrote buffers for set %s" llm-set-cursor))
      (message "Wrote buffers for set %s" llm-set-cursor))))

(defun llm-dump-set-to-files ()
  "Dump memories of all sessions in the current set to files."
  (interactive)
  (llm-init-globals)
  (let ((sessions (llm-get-set-sessions)))
    (if (null sessions)
        (progn
          (llm-log (format "Error: No sessions in set %s" llm-set-cursor))
          (error "No sessions in set %s" llm-set-cursor))
      (dolist (session sessions)
        (when (member session (llm-get-master-set))
          (llm-dump-session-memory-to-file session)))
      (llm-log (format "Dumped memories for set %s" llm-set-cursor))
      (message "Dumped memories for set %s" llm-set-cursor))))

(defun llm--log-reasoning (session-name vendor text)
  "Write TEXT to *Log Buffer* as VENDOR reasoning for SESSION-NAME.
Do nothing when TEXT is empty or not a string. Does not touch history
or the session display buffer."
  (when (and (stringp text) (not (string-empty-p (string-trim text))))
    (llm-log (format "Reasoning for %s (%s):\n%s"
                     (or session-name vendor) vendor text))))

(defun llm-extract-response-text (type data &optional session-name)
  "Extract response text from DATA based on TYPE.
Log a warning when the vendor stopped for length. SESSION-NAME is used
in that warning and in any reasoning trace. A missing string `content'
is a failure. Reasoning text is logged and is not copied into the result."
  (llm--warn-truncation type data session-name)
  (cond ((equal type "claude")
         (let ((content (cdr (assoc 'content data)))
               (stop (cdr (assoc 'stop_reason data))))
           (cond
            ((stringp content) content)
            ((vectorp content)
             (let ((texts '())
                   (thoughts '()))
               (dotimes (i (length content))
                 (let* ((item (aref content i))
                        (btype (cdr (assoc 'type item)))
                        (text (cdr (assoc 'text item)))
                        (thinking (cdr (assoc 'thinking item))))
                   (cond
                    ((and (equal btype "text") (stringp text))
                     (push text texts))
                    ((and (equal btype "thinking") (stringp thinking))
                     (push thinking thoughts)))))
               (when thoughts
                 (llm--log-reasoning session-name "claude"
                                     (mapconcat #'identity (nreverse thoughts) "\n\n")))
               (if texts
                   (mapconcat #'identity (nreverse texts) "\n")
                 (llm-log (format "Claude response had no text blocks (stop_reason %s): %S" stop data))
                 nil)))
            (t
             (llm-log (format "Claude response structure unexpected (stop_reason %s): %S" stop data))
             nil))))

        (t
         (let ((choices (cdr (assoc 'choices data))))
           (if (and choices (vectorp choices) (> (length choices) 0))
               (let* ((first-choice (aref choices 0))
                      (message (cdr (assoc 'message first-choice)))
                      (content (if message (cdr (assoc 'content message)) nil))
                      (reason (cdr (assoc 'finish_reason first-choice))))
                 (llm--log-reasoning session-name type
                                     (and message (cdr (assoc 'reasoning_content message))))
                 (if (stringp content)
                     content
                   (progn
                     (llm-log (format "Debug: Non-string content for %s (finish_reason %s): %S"
                                      type reason content))
                     nil)))
             (progn
               (llm-log (format "Debug: Choices not found or empty for %s: %S" type choices))
               nil))))))

(defun llm-set-processing-indicator (session-name enable)
  "Set or clear *PROCESSING* indicator in SESSION-NAME's buffer mode line."
  (let ((buffer (get-buffer (format "*%s*" session-name))))
    (when buffer
      (with-current-buffer buffer
        (setq mode-line-process (if enable " *PROCESSING*" nil))
        (message (if enable "Processing %s..." "Processing complete for %s") session-name)
        (force-mode-line-update))
      (redisplay t))))

(defun llm-send-buffer-to-current-session ()
  "Wrapper to send current buffer to current session."
  (interactive)
  (llm-init-globals)
  (if (null llm-session-cursor)
      (progn
        (let ((available-sessions (llm-get-master-set)))
          (if available-sessions
              (progn
                (setq llm-session-cursor (car available-sessions))
                (llm-log (format "No session selected. Automatically selected first available: %s" llm-session-cursor))
                (message "No session selected. Automatically selected: %s" llm-session-cursor))
            (llm-log "Error: No sessions exist to select. Please create a session first.")
            (error "No sessions exist to select. Please create a session first."))))
    (if (not (member llm-session-cursor (llm-get-master-set)))
        (progn
          (let ((available-sessions (llm-get-master-set)))
            (if available-sessions
                (let ((old-name llm-session-cursor))
                  (setq llm-session-cursor (car available-sessions))
                  (llm-log (format "Selected session %s does not exist in Master Set. Automatically selected first available: %s" old-name llm-session-cursor))
                  (message "Selected session %s does not exist. Automatically selected: %s" old-name llm-session-cursor))
              (llm-log (format "Error: Selected session %s does not exist and no other sessions available." llm-session-cursor))
              (error "Selected session %s does not exist and no other sessions available." llm-session-cursor))))
      (llm-log (format "Attempting to send to current session: %s" llm-session-cursor))
      (let* ((input-buffer (current-buffer))
             (input-content (with-current-buffer input-buffer (string-trim (buffer-string))))
             (output-buffer (generate-new-buffer (format "*llm-output-%s*" llm-session-cursor))))
        (unwind-protect
            (let ((response-text (llm-send-buffer-to-session llm-session-cursor input-buffer output-buffer)))
              (llm--append-history llm-session-cursor input-content response-text))
          (when (buffer-live-p output-buffer)
            (kill-buffer output-buffer)))))))

(defun llm-run-session-chain ()
  "Chain current buffer through sessions in set, piping outputs without history updates."
  (interactive)
  (llm-init-globals)
  (let ((sessions (llm-get-set-sessions)))
    (if (< (length sessions) 2)
        (error "At least two valid sessions required in set %s" llm-set-cursor)
      (let ((valid-sessions (cl-remove-if-not (lambda (s) (member s (llm-get-master-set))) sessions)))
        (if (< (length valid-sessions) 2)
            (error "At least two valid sessions required in set %s" llm-set-cursor)
          (let ((current-input (with-current-buffer (current-buffer)
                                (string-trim (buffer-string)))))
            (if (string-empty-p current-input)
                (error "Input buffer is empty")
              (with-temp-buffer
                (insert current-input)
                (let ((input-buffer (current-buffer)))
                  (dolist (session valid-sessions)
                    (with-temp-buffer
                      (let ((output-buffer (current-buffer)))
                        (llm-log (format "Chaining to session %s" session))
                        (let ((response-text (llm-send-buffer-to-session session input-buffer output-buffer)))
                          (with-current-buffer input-buffer
                            (erase-buffer)
                            (insert response-text)))))))))))))))

(defun llm-write-current-session-to-file ()
  "Wrapper to write current session buffer to file."
  (interactive)
  (if (null llm-session-cursor)
      (progn
        (llm-log "Error: No session selected")
        (error "No session selected"))
    (llm-write-session-buffer-to-file llm-session-cursor)))

(defun llm-dump-current-session-to-file ()
  "Wrapper to dump current session memory to file."
  (interactive)
  (if (null llm-session-cursor)
      (progn
        (llm-log "Error: No session selected")
        (error "No session selected"))
    (llm-dump-session-memory-to-file llm-session-cursor)))

(defun llm-erase-current-buffer ()
  "Erase the current buffer without affecting session history."
  (interactive)
  (erase-buffer)
  (llm-log (format "Erased current buffer %s" (buffer-name)))
  (message "Erased current buffer %s" (buffer-name)))

(defun llm-erase-set-buffers ()
  "Erase all session buffers in the set pointed to by llm-set-cursor."
  (interactive)
  (llm-init-globals)
  (let ((sessions (llm-get-set-sessions)))
    (if (null sessions)
        (progn
          (llm-log (format "No sessions in set %s" llm-set-cursor))
          (message "No sessions in set %s" llm-set-cursor))
      (dolist (session sessions)
        (let ((buffer (get-buffer (format "*%s*" session))))
          (when buffer
            (with-current-buffer buffer
              (erase-buffer)
              (llm-log (format "Erased buffer *%s*" session))))))
      (llm-log (format "Erased session buffers in set %s" llm-set-cursor))
      (message "Erased session buffers in set %s" llm-set-cursor))))

(defun llm-change-session-directory (session-name directory)
  "Change the working directory for SESSION-NAME to DIRECTORY."
  (interactive (list (or llm-session-cursor
                        (completing-read "Select session: " (llm-get-master-set) nil t))
                     (read-directory-name "Working directory: " default-directory)))
  (llm-init-globals)
  (let ((metadata (assoc session-name llm-session-metadata)))
    (if metadata
        (progn
          (setf (cdr (assoc 'directory (cdr metadata))) directory)
          (llm-log (format "Changed directory for session %s to %s" session-name directory))
          (message "Changed directory for session %s to %s" session-name directory))
      (llm-log (format "Session %s not found" session-name))
      (message "Session %s not found" session-name))))

(defun llm-change-set-directory (directory)
  "Change the working directory for all sessions in the set pointed to by llm-set-cursor to DIRECTORY."
  (interactive (list (read-directory-name "Working directory: " default-directory)))
  (llm-init-globals)
  (let ((sessions (llm-get-set-sessions)))
    (if (null sessions)
        (progn
          (llm-log (format "No sessions in set %s" llm-set-cursor))
          (message "No sessions in set %s" llm-set-cursor))
      (dolist (session sessions)
        (llm-change-session-directory session directory)))))

(defun llm-broadcast-session-to-set ()
  "Send current buffer to session-cursor's session, broadcast output to set-cursor's set."
  (interactive)

  (unless llm-session-cursor
    (error "No session selected"))

  (let ((temp-output (generate-new-buffer "*llm-temp-output*")))
    (unwind-protect
        (progn
          (llm-send-buffer-to-session llm-session-cursor (current-buffer) temp-output)
          (dolist (session (llm-get-set-sessions))
            (when (member session (llm-get-master-set))
              (let ((input-buffer (generate-new-buffer (format "*llm-input-%s*" session)))
                    (output-buffer (generate-new-buffer (format "*llm-output-%s*" session))))
                (unwind-protect
                    (progn
                      (with-current-buffer input-buffer
                        (insert-buffer-substring temp-output))
                      (condition-case err
                          (llm-send-buffer-to-session session input-buffer output-buffer)
                        (error
                         (llm-log (format "Error broadcasting to %s: %S" session err)))))
                  (when (buffer-live-p input-buffer)
                    (kill-buffer input-buffer))
                  (when (buffer-live-p output-buffer)
                    (kill-buffer output-buffer)))))))
      (when (buffer-live-p temp-output)
        (kill-buffer temp-output))))
  (llm-log "Broadcast completed"))

(defun llm-select-collector ()
  "Select a session to set as the collector cursor."
  (interactive)
  (llm-init-globals)
  (if (null (llm-get-master-set))
      (progn
        (llm-log "Error: No active sessions to select")
        (error "No active sessions"))
    (let* ((name (completing-read "Select collector session: " (llm-get-master-set) nil t)))
      (setq llm-collector-cursor name)
      (llm-log (format "Selected collector session %s" name))
      (message "Selected collector session %s" name))))

(defun llm-funnel-set-to-session ()
  "Send current buffer to sessions in set, collect outputs, and send to collector session."
  (interactive)
  (llm-init-globals)
  (unless llm-set-cursor
    (llm-log "Error: No set selected")
    (error "No set selected"))
  (unless llm-collector-cursor
    (llm-log "Error: No collector session selected")
    (error "No collector session selected"))
  (let ((sessions (llm-get-set-sessions))
        (collector llm-collector-cursor))
    (llm-log (format "Funneling from set %s to collector %s" llm-set-cursor collector))
    (let ((temp-buffers '()))
      (unwind-protect
          (progn
            (dolist (session sessions)
              (if (not (member session (llm-get-master-set)))
                  (llm-log (format "Skipping %s: not in master set" session))
                (llm-log (format "Processing session %s" session))
                (let ((temp-output (generate-new-buffer (format "*llm-temp-%s*" session))))
                  (push temp-output temp-buffers)
                  (condition-case err
                      (llm-send-buffer-to-session session (current-buffer) temp-output)
                    (error
                     (llm-log (format "Error processing %s: %S" session err))
                     (with-current-buffer temp-output
                       (erase-buffer)
                       (insert (format "<ERROR: %s>" (error-message-string err)))))))))
            (unless temp-buffers
              (llm-log (format "Error: No valid sessions in set %s" llm-set-cursor))
              (error "No valid sessions in set %s" llm-set-cursor))
            (let ((concat-buffer (generate-new-buffer "*llm-concat-output*")))
              (unwind-protect
                  (progn
                    (with-current-buffer concat-buffer
                      (dolist (buf (reverse temp-buffers))
                        (insert (format "--- Output from %s ---\n" (buffer-name buf)))
                        (insert-buffer-substring buf)
                        (insert "\n")))
                    (llm-log (format "Sending concatenated output to collector %s" collector))
                    (let ((collector-output (generate-new-buffer "*llm-collector-output*")))
                      (unwind-protect
                          (condition-case err
                              (llm-send-buffer-to-session collector concat-buffer collector-output)
                            (error
                             (llm-log (format "Error sending to collector %s: %S" collector err))))
                        (when (buffer-live-p collector-output)
                          (kill-buffer collector-output)))))
                (when (buffer-live-p concat-buffer)
                  (kill-buffer concat-buffer)))))
        (dolist (buf temp-buffers)
          (when (buffer-live-p buf)
            (kill-buffer buf))))
      (llm-log "Funnel operation completed"))))

(defun llm-select-emitter ()
  "Select a session to set as the emitter cursor."
  (interactive)
  (llm-init-globals)
  (if (null (llm-get-master-set))
      (progn
        (llm-log "Error: No active sessions to select")
        (error "No active sessions"))
    (let* ((name (completing-read "Select emitter session: " (llm-get-master-set) nil t)))
      (setq llm-emitter-cursor name)
      (llm-log (format "Selected emitter session %s" name))
      (message "Selected emitter session %s" name))))

(defun llm-select-stage ()
  "Select a buffer to set as the stage cursor."
  (interactive)
  (llm-init-globals)
  (let* ((buffer-name (completing-read "Select stage buffer: " (mapcar #'buffer-name (buffer-list)) nil t)))
    (setq llm-stage-cursor buffer-name)
    (llm-log (format "Selected stage buffer %s" buffer-name))
    (message "Selected stage buffer %s" buffer-name)))

(defun llm-reset-emitter ()
  "Clear the emitter cursor."
  (interactive)
  (setq llm-emitter-cursor nil))

(defun llm-reset-collector ()
  "Clear the collector cursor."
  (interactive)
  (setq llm-collector-cursor nil))

(defun create-16-window-layout ()
  "Create a 4x4 grid of 16 windows and assign unique buffers to them."
  (interactive)
  (delete-other-windows)
  (dotimes (_ 3)
    (split-window-right))
  (let ((columns (window-list)))
    (dolist (col columns)
      (select-window col)
      (dotimes (_ 3)
        (split-window-below))))
  (let ((window-list (window-list))
        (buffer-counter 1))
    (dolist (win window-list)
      (select-window win)
      (switch-to-buffer (get-buffer-create (format "buffer-%d" buffer-counter)))
      (setq buffer-counter (1+ buffer-counter))))
  (balance-windows))

(defun save-16-window-layout ()
  "Save the current 16-window layout to register 'w'."
  (interactive)
  (window-configuration-to-register ?w)
  (message "Saved 16-window layout to register 'w'."))

(defun restore-16-window-layout ()
  "Restore the 16-window layout from register 'w'."
  (interactive)
  (jump-to-register ?w)
  (message "Restored 16-window layout from register 'w'."))

(defun llm-setup-from-org-config ()
  "Set up LLM session manager from an Org config file. Assumes interactive use."
  (interactive)
  (llm-init-globals)

  (let* ((file (read-file-name "Org config file: " nil nil t))
         (file-content (when (file-exists-p file)
                         (with-temp-buffer
                           (insert-file-contents file)
                           (buffer-string)))))

    (unless file-content
      (llm-log (format "Error: Config file %s does not exist or is empty" file))
      (error "Config file %s does not exist or is empty" file))

    (with-current-buffer (llm--buffer-for-overwrite llm-master-set-buffer)
      (erase-buffer))
    (setq llm-session-metadata nil)
    (setq llm-session-history nil)

    (let ((stage-cursor nil)
          (emitter-cursor nil)
          (collector-cursor nil))

      (if (string-match "^\\*\\* stage-cursor \\(.*\\)" file-content)
          (setq stage-cursor (match-string 1 file-content))
        (llm-log "Error: Missing stage-cursor in config")
        (error "Missing stage-cursor in config"))

      (when (string-match "^\\*\\* emitter-session \\(.*\\)" file-content)
        (let ((value (match-string 1 file-content)))
          (unless (string= value "nil")
            (setq emitter-cursor value))))

      (when (string-match "^\\*\\* collector-session \\(.*\\)" file-content)
        (let ((value (match-string 1 file-content)))
          (unless (string= value "nil")
            (setq collector-cursor value))))

      (setq llm-stage-cursor stage-cursor)
      (setq llm-emitter-cursor emitter-cursor)
      (setq llm-collector-cursor collector-cursor)

      (llm-log (format "Set cursors - Stage: %s, Emitter: %s, Collector: %s"
                     stage-cursor
                     (or emitter-cursor "nil")
                     (or collector-cursor "nil")))

      (let ((sessions nil)
            (start 0)
            (session-pattern "^\\*\\* \\([^\n:]+\\)[^\n]*\n[^\n]*:PROPERTIES:[^\n]*\n[^\n]*:TYPE: \\([^\n]+\\)[^\n]*\n[^\n]*:MODEL: \\([^\n]+\\)"))

        (while (string-match session-pattern file-content start)
          (let ((name (match-string 1 file-content))
                (type (match-string 2 file-content))
                (model (match-string 3 file-content)))
            (push (list name type model) sessions)
            (llm-log (format "Found session: %s (type: %s, model: %s)" name type model)))
          (setq start (match-end 0)))

        (unless sessions
          (llm-log "Error: No sessions defined in config")
          (error "No sessions defined in config"))

        (setq sessions (nreverse sessions))

        (dolist (session sessions)
          (let ((name (nth 0 session))
                (type (nth 1 session))
                (model (nth 2 session)))

            (llm-log (format "Creating session: %s" name))

            (with-current-buffer (llm--buffer-for-overwrite (format "*%s*" name))
              (erase-buffer)
              (insert (format "Session %s (%s, %s)\n\n" name type model)))

            (with-current-buffer (get-buffer-create llm-master-set-buffer)
              (goto-char (point-max))
              (insert (format "%s\n" name)))

            (push (cons name (list (cons 'type type)
                                   (cons 'model model)
                                   (cons 'directory default-directory)))
                  llm-session-metadata)
            (push (cons name nil) llm-session-history)))

        (let ((master-set (with-current-buffer (get-buffer-create llm-master-set-buffer)
                            (buffer-string))))
          (llm-log (format "Master set after creating sessions: %s" master-set)))

        (with-current-buffer (llm--buffer-for-overwrite stage-cursor)
          (erase-buffer)
          (let ((start 0)
                (stage-pattern "^\\*\\* \\([^\n]+\\)"))

            (when (string-match "^\\* Stages\n" file-content)
              (let ((stages-section (substring file-content (match-end 0))))

                (when (string-match "^\\* " stages-section)
                  (setq stages-section (substring stages-section 0 (match-beginning 0))))

                (setq start 0)
                (while (string-match stage-pattern stages-section start)
                  (let ((stage-name (match-string 1 stages-section)))
                    (insert (format "%s\n" stage-name))
                    (llm-log (format "Found stage: %s" stage-name)))
                  (setq start (match-end 0)))))))

        (when (string-match "^\\* Sets\n" file-content)
          (let ((sets-section (substring file-content (match-end 0)))
                current-set)

            (when (string-match "^\\* " sets-section)
              (setq sets-section (substring sets-section 0 (match-beginning 0))))

            (dolist (line (split-string sets-section "\n" t))
              (cond
               ((string-match "^\\*\\* \\(.*\\)" line)
                (setq current-set (match-string 1 line))
                (with-current-buffer (llm--buffer-for-overwrite current-set)
                  (erase-buffer))
                (llm-log (format "Found set: %s" current-set)))

               ((and current-set (string-match "^\\*\\*\\* \\(.*\\)" line))
                (let ((session (match-string 1 line)))
                  (with-current-buffer (get-buffer-create current-set)
                    (insert (format "%s\n" session))
                    (llm-log (format "  Session in %s: %s" current-set session)))))))))

      (dolist (stage-name (with-current-buffer (get-buffer stage-cursor)
                            (split-string (buffer-string) "\n" t)))
        (when-let ((stage-buffer (get-buffer stage-name)))
          (with-current-buffer stage-buffer
            (let ((sessions (split-string (buffer-string) "\n" t)))
              (dolist (session sessions)
                (unless (member session (llm-get-master-set))
                  (llm-log (format "Warning: Session %s in set %s not in master set"
                                 session stage-name))))))))

      (create-16-window-layout)

      (let* ((all-session-buffers (mapcar (lambda (sess-meta)
                                            (get-buffer (format "*%s*" (car sess-meta))))
                                          llm-session-metadata))
             (stage-buffer (get-buffer stage-cursor))
             (set-names (with-current-buffer stage-buffer
                           (split-string (buffer-string) "\n" t)))
             (set-buffers (mapcar #'get-buffer set-names))
             (all-buffers (append
                           (list (find-file-noselect file))
                           (list stage-buffer)
                           set-buffers
                           all-session-buffers
                           (list (get-buffer llm-master-set-buffer))
                           (list (get-buffer llm-log-buffer)))))

        (let ((windows (window-list))
              (win-idx 0))

          (dolist (buf all-buffers)
            (when (and buf (< win-idx (length windows)))
              (select-window (nth win-idx windows))
              (switch-to-buffer buf)
              (setq win-idx (1+ win-idx))))

          (while (< win-idx (length windows))
            (select-window (nth win-idx windows))
            (switch-to-buffer (get-buffer-create (format "buffer-%d" (1+ win-idx))))
            (setq win-idx (1+ win-idx)))))

      (llm-log (format "Setup complete from %s" file))
      (message "Setup complete from %s" file)))))

(defun llm-run-stage ()
  "Run the staging pipeline as a matrix of rows (chains) and columns (stages).

Stages are columns. Pipes are rows. Workflow is left to right.
The stage buffer lists set names (one set per column). Each set
buffer lists sessions top to bottom (one session per row). Row i
is the i-th session in every column.

Optional emitter preprocesses the current buffer once; that output
is copied onto every row. Optional collector concatenates finished
row buffers and sends them to the collector session.

Without an emitter the current buffer is the seed for all first-stage
sessions. Without a collector last-stage output remains in each
session display buffer."
  (interactive)
  (llm-init-globals)
  (unless (and llm-stage-cursor (get-buffer llm-stage-cursor))
    (llm-log "Error: No stage buffer selected")
    (error "No stage buffer selected"))
  (let ((stages (with-current-buffer llm-stage-cursor
                  (split-string (buffer-string) "\n" t))))
    (if (null stages)
        (progn
          (llm-log "Error: No stages defined in stage buffer")
          (error "No stages defined in stage buffer"))
      (let* ((sessions-first (progn
                               (llm--validate-cursors)
                               (llm--validate-stages stages)))
             (num-rows (length sessions-first))
             (initial-input (if llm-emitter-cursor
                                (let ((emitter-output (generate-new-buffer "*llm-emitter-output*")))
                                  (unwind-protect
                                      (progn
                                        (llm-log (format "Processing emitter %s" llm-emitter-cursor))
                                        (condition-case err
                                            (llm-send-buffer-to-session llm-emitter-cursor
                                                                        (current-buffer)
                                                                        emitter-output)
                                          (error
                                           (llm-log (format "Failed to process emitter %s: %s"
                                                            llm-emitter-cursor
                                                            (error-message-string err)))
                                           (error "Failed to process emitter %s: %s"
                                                  llm-emitter-cursor
                                                  (error-message-string err))))
                                        (with-current-buffer emitter-output
                                          (let ((content (string-trim (buffer-string))))
                                            (if (string-empty-p content)
                                                (progn
                                                  (llm-log "Warning: Emitter output is empty")
                                                  "")
                                              (llm-log (format "Emitter output: %s"
                                                               (if (> (length content) 50)
                                                                   (concat (substring content 0 50) "...")
                                                                 content)))
                                              content))))
                                    (when (buffer-live-p emitter-output)
                                      (llm-log (format "Cleaning up emitter buffer %s" (buffer-name emitter-output)))
                                      (kill-buffer emitter-output))))
                              (with-current-buffer (current-buffer)
                                (let ((content (string-trim (buffer-string))))
                                  (llm-log (format "Using current buffer input: %s"
                                                   (if (> (length content) 50)
                                                       (concat (substring content 0 50) "...")
                                                     content)))
                                  content)))))
        (if (string-empty-p initial-input)
            (progn
              (llm-log "Error: Initial input is empty")
              (error "Initial input is empty"))
          (let ((row-buffers
                 (mapcar (lambda (i)
                           (generate-new-buffer (format "*llm-row-%d*" i)))
                         (number-sequence 1 num-rows))))
            (unwind-protect
                (progn
                  (dolist (buf row-buffers)
                    (with-current-buffer buf
                      (erase-buffer)
                      (insert initial-input))
                    (llm-log (format "Initialized row buffer %s with input: %s"
                                     (buffer-name buf)
                                     (if (> (length initial-input) 50)
                                         (concat (substring initial-input 0 50) "...")
                                       initial-input))))
                  (llm-process-stages stages row-buffers)
                  (when llm-collector-cursor
                    (let ((concat-buffer (generate-new-buffer "*llm-concat-output*")))
                      (unwind-protect
                          (progn
                            (with-current-buffer concat-buffer
                              (llm-log "Concatenating row buffer outputs for collector")
                              (let ((has-content nil))
                                (dotimes (row num-rows)
                                  (let* ((buf (nth row row-buffers))
                                         (content (with-current-buffer buf
                                                    (string-trim (buffer-string)))))
                                    (if (string-empty-p content)
                                        (llm-log (format "Warning: Row buffer %s (row %d) is empty"
                                                         (buffer-name buf) (1+ row)))
                                      (setq has-content t)
                                      (llm-log (format "Row buffer %s (row %d) content: %s"
                                                       (buffer-name buf) (1+ row)
                                                       (if (> (length content) 50)
                                                           (concat (substring content 0 50) "...")
                                                         content))))
                                    (insert (format "--- Output from row %d (%s) ---\n"
                                                    (1+ row) (buffer-name buf)))
                                    (insert (if (string-empty-p content) "<empty>" content))
                                    (insert "\n")))
                                (let ((concat-content (string-trim (buffer-string))))
                                  (if (not has-content)
                                      (llm-log "Warning: All row buffers are empty, collector will receive placeholder output")
                                    (llm-log (format "Concatenated output: %s"
                                                     (if (> (length concat-content) 50)
                                                         (concat (substring concat-content 0 50) "...")
                                                       concat-content)))))))
                            (llm-log (format "Sending concatenated output to collector %s" llm-collector-cursor))
                            (let ((collector-output (generate-new-buffer "*llm-collector-output*")))
                              (unwind-protect
                                  (progn
                                    (condition-case err
                                        (llm-send-buffer-to-session llm-collector-cursor concat-buffer collector-output)
                                      (error
                                       (llm-log (format "Failed to send to collector %s: %s"
                                                        llm-collector-cursor
                                                        (error-message-string err)))
                                       (error "Failed to send to collector %s: %s"
                                              llm-collector-cursor
                                              (error-message-string err))))
                                    (with-current-buffer collector-output
                                      (let ((content (string-trim (buffer-string))))
                                        (if (string-empty-p content)
                                            (llm-log "Warning: Collector output is empty")
                                          (llm-log (format "Collector output: %s"
                                                           (if (> (length content) 50)
                                                               (concat (substring content 0 50) "...")
                                                             content)))))))
                                (when (buffer-live-p collector-output)
                                  (llm-log (format "Cleaning up collector buffer %s" (buffer-name collector-output)))
                                  (kill-buffer collector-output)))))
                        (when (buffer-live-p concat-buffer)
                          (llm-log (format "Cleaning up concat buffer %s" (buffer-name concat-buffer)))
                          (kill-buffer concat-buffer)))))
                  (llm-log "Execution complete"))
              (dolist (buf row-buffers)
                (when (buffer-live-p buf)
                  (llm-log (format "Cleaning up row buffer %s" (buffer-name buf)))
                  (kill-buffer buf))))))))))

(defun llm-process-stages (stages row-buffers)
  "Recursively process each stage column, updating row buffers for each session.
Assumes all stages have the same number of sessions as the first stage.
STAGES are columns; each row buffer is one pipe running left to right."
  (when stages
    (let* ((stage (car stages))
           (sessions (with-current-buffer stage
                       (split-string (buffer-string) "\n" t))))
      (llm-log (format "Processing stage %s with %d sessions" stage (length sessions)))
      (dotimes (row (length row-buffers))
        (let* ((session (nth row sessions))
               (input-buf (nth row row-buffers))
               (output-buf (generate-new-buffer (format "*llm-temp-%s*" session))))
          (unwind-protect
              (progn
                (unless session
                  (llm-log (format "Error: Missing session for row %d in stage %s" (1+ row) stage))
                  (error "Missing session for row %d in stage %s" (1+ row) stage))
                (llm-log (format "Processing session %s for row %d in stage %s" session (1+ row) stage))
                (condition-case err
                    (llm-send-buffer-to-session session input-buf output-buf)
                  (error
                   (llm-log (format "Failed to process session %s for row %d in stage %s: %s"
                                    session (1+ row) stage (error-message-string err)))
                   (error "Failed to process session %s: %s" session (error-message-string err))))
                (with-current-buffer input-buf
                  (erase-buffer)
                  (let ((content (with-current-buffer output-buf
                                   (string-trim (buffer-string)))))
                    (if (string-empty-p content)
                        (progn
                          (llm-log (format "Warning: Output for session %s in row %d is empty"
                                           session (1+ row)))
                          (insert ""))
                      (insert content)
                      (llm-log (format "Updated row buffer %s with output: %s"
                                       (buffer-name input-buf)
                                       (if (> (length content) 50)
                                           (concat (substring content 0 50) "...")
                                         content)))))))
            (when (buffer-live-p output-buf)
              (llm-log (format "Cleaning up temp buffer %s" (buffer-name output-buf)))
              (kill-buffer output-buf)))))
      (llm-process-stages (cdr stages) row-buffers))))

;; Keybindings
(global-set-key (kbd "C-c m") 'llm-create-session)
(global-set-key (kbd "C-c k") 'llm-end-session)
(global-set-key (kbd "C-c s") 'llm-select-session)
(global-set-key (kbd "C-c y") 'llm-send-buffer-to-current-session)
(global-set-key (kbd "C-c w") 'llm-write-current-session-to-file)
(global-set-key (kbd "C-c d") 'llm-dump-current-session-to-file)
(global-set-key (kbd "C-c S") 'llm-select-set)
(global-set-key (kbd "C-c Y") 'llm-send-buffer-to-set)
(global-set-key (kbd "C-c W") 'llm-write-set-to-files)
(global-set-key (kbd "C-c D") 'llm-dump-set-to-files)
(global-set-key (kbd "C-c n") 'llm-run-session-chain)
(global-set-key (kbd "C-c e") 'llm-erase-current-buffer)
(global-set-key (kbd "C-c E") 'llm-erase-set-buffers)
(global-set-key (kbd "C-c c") 'llm-change-session-directory)
(global-set-key (kbd "C-c C") 'llm-change-set-directory)
(global-set-key (kbd "C-c B") 'llm-broadcast-session-to-set)
(global-set-key (kbd "C-c .") 'llm-select-collector)
(global-set-key (kbd "C-c F") 'llm-funnel-set-to-session)
(global-set-key (kbd "C-c ,") 'llm-select-emitter)
(global-set-key (kbd "C-c $") 'llm-select-stage)
(global-set-key (kbd "C-c P") 'llm-run-stage)

(global-set-key (kbd "C-c 6") 'create-16-window-layout)
(global-set-key (kbd "C-c [") 'save-16-window-layout)
(global-set-key (kbd "C-c ]") 'restore-16-window-layout)

(global-set-key (kbd "C-c l") 'llm-setup-from-org-config)

(provide 'llm-session-manager)
;;; llm-session-manager.el ends here
