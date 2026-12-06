(defun llm--read-key (filename)
  "Read a single-line API key from ~/.emacs.d/FILENAME, trimming whitespace."
  (let* ((fullpath (expand-file-name filename "~/.emacs.d/"))
         (contents (when (file-exists-p fullpath)
                     (with-temp-buffer
                       (insert-file-contents fullpath)
                       (string-trim (buffer-string))))))
    (or contents
        (error "Missing API key file: %s" fullpath))))

(defconst llm-api-keys
  `(("chatgpt"  . ,(llm--read-key "openai-api-key"))
    ("claude"   . ,(llm--read-key "anthropic-api-key"))
    ("grok"     . ,(llm--read-key "xai-api-key"))
    ("qwen"     . "dummy"))
  "Association list of vendor → API key, read from ~/.emacs.d/ files.")

