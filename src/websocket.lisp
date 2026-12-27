(in-package #:http-backend-java)

;;; java.net.http.WebSocket (RFC 6455) — ABCL.

(defparameter +default-max-message-octets+ (* 16 1024 1024)
  "Largest incoming message for a client made without :MAX-MESSAGE-OCTETS.")

(defclass java-ws-connection (ws-connection)
  ((websocket :initarg :websocket :accessor java-ws-websocket)
   (handlers :initform (make-hash-table :test #'eq)
             :accessor java-ws-handlers)
   (lock :initform (bt:make-lock "java-ws") :reader java-ws-lock)
   ;; the message that is coming in: its parts, newest first, and their octets
   (parts :initform '() :accessor java-ws-parts)
   (parts-octets :initform 0 :accessor java-ws-parts-octets)
   (max-message-octets :initarg :max-message-octets :reader java-ws-max-message-octets)
   ;; NIL, a function that reports a message that came before its handler, or T
   ;; once such messages are dropped: %WS-MESSAGE, under HELD-LOCK
   (held :initform nil :accessor java-ws-held)
   (held-lock :initform (bt:make-lock "java-ws-held") :reader java-ws-held-lock)
   (closed-p :initform nil :accessor java-ws-closed-p)))

#+abcl
(defun %ws-fire (conn event &rest args)
  (let ((fn (gethash event (java-ws-handlers conn))))
    (when fn (ignore-errors (apply fn args)))))

#+abcl
(defun %ws-ended (conn)
  (setf (java-ws-closed-p conn) t
        (ready-state conn) :closed))

#+abcl
(defun %ws-call (ws method types &rest args)
  "Call METHOD of java.net.http.WebSocket through that interface: the class of WS
is internal to the JDK, and a JCALL by name is refused on it (Java 17+)."
  (apply #'java:jcall (apply #'java:jmethod "java.net.http.WebSocket" method types) ws args))

#+abcl
(defun %ws-next (ws)
  "Ask WS for one more event. The listener does so after each one: without a
request java.net.http reports nothing, the peer's close included (#7)."
  (%ws-call ws "request" '("long") 1))

#+abcl
(defun %ws-join (future)
  (java:jcall (java:jmethod "java.util.concurrent.CompletableFuture" "join") future))

#+abcl
(defun %ws-message (conn ws message)
  "Report MESSAGE and ask for the next event. Without a :MESSAGE handler, and
before the first send, hold it and ask for nothing: CONNECT returns before the
user can register one."
  (flet ((report ()
           (%ws-fire conn :message message)
           (%ws-next ws)))
    (unless (bt:with-lock-held ((java-ws-held-lock conn))
              (unless (or (java-ws-held conn) (gethash :message (java-ws-handlers conn)))
                (setf (java-ws-held conn) #'report)))
      (report))))

#+abcl
(defun %ws-release (conn)
  "Report the held message, if any, and hold none from now on."
  (let ((held (bt:with-lock-held ((java-ws-held-lock conn))
                (shiftf (java-ws-held conn) t))))
    (when (functionp held) (funcall held))))

#+abcl
(defun %utf-8-octets (string)
  (loop for char across string
        for code = (char-code char)
        sum (cond ((< code #x80) 1)
                  ((< code #x800) 2)
                  ((<= #xD800 code #xDFFF) 2) ; half of a pair, which takes 4
                  (t 3))))

#+abcl
(defun %ws-too-large (conn ws)
  "Close with 1008 (java.net.http lets no client send 1009) and report a
WS-PROTOCOL-ERROR."
  (setf (java-ws-parts conn) '())
  (%ws-ended conn)
  (ignore-errors
    (%ws-join (%ws-call ws "sendClose" '("int" "java.lang.String") 1008 "")))
  (ignore-errors (%ws-call ws "abort" '()))
  (%ws-fire conn :error
            (make-condition 'ws-protocol-error
                            :message (format nil "a message of more than ~D octets"
                                             (java-ws-max-message-octets conn)))))

#+abcl
(defun %ws-whole (conn text-p)
  "The message in CONN's parts, as a string or as octets; the parts are gone."
  (let ((parts (nreverse (shiftf (java-ws-parts conn) '())))
        (size (shiftf (java-ws-parts-octets conn) 0)))
    (if text-p
        (with-output-to-string (out)
          (dolist (part parts) (write-string part out)))
        (let ((octets (make-array size :element-type '(unsigned-byte 8)))
              (start 0))
          (dolist (part parts octets)
            (replace octets part :start1 start)
            (incf start (length part)))))))

#+abcl
(defun %ws-part (conn ws part octets last)
  "Take PART (a string or octets) of a message, OCTETS long; with LAST report
the message. java.net.http also splits a long message that came in one frame."
  (when (plusp octets) (push part (java-ws-parts conn)))
  (cond ((> (incf (java-ws-parts-octets conn) octets) (java-ws-max-message-octets conn))
         (%ws-too-large conn ws))
        ((if (java:java-object-p last) (%jcall "booleanValue" last) last)
         (%ws-message conn ws (%ws-whole conn (stringp part))))
        (t (%ws-next ws))))

#+abcl
(defun %make-ws-listener (conn)
  (java:jinterface-implementation
   "java.net.http.WebSocket$Listener"
   "onOpen"
   (lambda (ws)
     (setf (java-ws-websocket conn) ws
           (ready-state conn) :open)
     (%ws-fire conn :open)
     (%ws-next ws)
     nil)
   "onText"
   (lambda (ws data last)
     ;; DATA is a CharSequence, a CharBuffer in fact
     (let ((text (java:jcall (java:jmethod "java.lang.Object" "toString") data)))
       (%ws-part conn ws text (%utf-8-octets text) last))
     nil)
   "onBinary"
   (lambda (ws data last)
     (let* ((n (%jcall "remaining" data)) ; java.nio.ByteBuffer
            (arr (java:jnew-array "byte" n)))
       (%jcall "get" data arr)
       (%ws-part conn ws (%jbytes-to-octets arr) n last))
     nil)
   "onPing"
   (lambda (ws message)
     (%ws-fire conn :pong (%jbytes-to-octets
                           (let* ((n (%jcall "remaining" message))
                                  (arr (java:jnew-array "byte" n)))
                             (%jcall "get" message arr)
                             arr)))
     (%ws-next ws)
     nil)
   "onPong"
   (lambda (ws message)
     (declare (ignore message))
     (%ws-fire conn :pong)
     (%ws-next ws)
     nil)
   "onClose"
   (lambda (ws status-code reason)
     (declare (ignore ws))
     (%ws-ended conn)
     (%ws-fire conn :close status-code reason)
     nil)
   "onError"
   (lambda (ws error)
     (declare (ignore ws))
     (%ws-ended conn)
     (%ws-fire conn :error error)
     nil)))

(defmethod connect ((backend java-backend) client url &key transport)
  (declare (ignore transport))
  #+abcl
  (let* ((jclient (%ensure-http-client backend
                                       :verify (ws-client-verify client)))
         (builder (%jcall "newWebSocketBuilder" jclient))
         (headers (append (ws-client-headers client)
                          (when (ws-client-auth client)
                            (let ((h (inject-auth-range-headers
                                      nil :auth (ws-client-auth client))))
                              h))))
         (conn (make-instance 'java-ws-connection
                              :url url
                              :max-message-octets (or (ws-client-max-message-octets client)
                                                      +default-max-message-octets+)
                              :ready-state :connecting)))
    (dolist (pair headers)
      (ignore-errors
        (%jcall "header" builder (car pair) (princ-to-string (cdr pair)))))
    (when (ws-client-protocols client)
      (let* ((protos (mapcar #'princ-to-string
                             (let ((p (ws-client-protocols client)))
                               (if (listp p) p (list p)))))
             (first (first protos))
             (rest (rest protos))
             (arr (java:jnew-array "java.lang.String" (length rest))))
        (loop for i from 0 for s in rest
              do (setf (java:jarray-ref arr i) s))
        (%jcall "subprotocols" builder first arr)))
    (let* ((uri (java:jnew "java.net.URI" url))
           (fut (%jcall "buildAsync" builder uri (%make-ws-listener conn)))
           (ws (%jcall "join" fut)))
      (setf (java-ws-websocket conn) ws)
      conn))
  #-abcl
  (error 'unsupported-operation :operation 'connect
         :message "http-backend-java requires ABCL"))

(defmethod on-event ((connection java-ws-connection) event handler)
  (setf (gethash event (java-ws-handlers connection)) handler)
  #+abcl (when (eq event :message) (%ws-release connection))
  connection)

#+abcl
(defun %ws-send (conn operation start)
  "Call START with CONN's java.net.http.WebSocket; it starts a send and returns
the CompletableFuture. Wait for that, one send at a time: java.net.http fails a
second one (\"Send pending\"). -> true when sent, NIL when the message was dropped
(CONTINUE). WS-CONNECTION-CLOSED on a closed connection, or when the write
fails, which closes it (#7); WS-CONNECTION-ERROR when java.net.http refuses the
message."
  (when (ensure-connection-open conn operation)
    (%ws-release conn)
    (handler-case
        (bt:with-lock-held ((java-ws-lock conn))
          (%ws-join (funcall start (java-ws-websocket conn)))
          t)
      (java:java-exception (condition)
        (cond ((java:jinstance-of-p (let ((throwable (java:java-exception-cause condition)))
                                      ;; join wraps the cause
                                      (or (%jcall "getCause" throwable) throwable)) "java.io.IOException")
               (%ws-ended conn)
               (error 'ws-connection-closed :connection conn :operation operation
                                            :cause condition))
              (t (error 'ws-connection-error :cause condition
                                             :message "java.net.http refused the message")))))))

(defmethod send-text ((connection java-ws-connection) text &key)
  #+abcl
  (when (%ws-send connection 'send-text
                  (lambda (ws)
                    (%ws-call ws "sendText" '("java.lang.CharSequence" "boolean")
                              text (java:make-immediate-object t :boolean))))
    text)
  #-abcl
  (error 'unsupported-operation :operation 'send-text))

(defmethod send-binary ((connection java-ws-connection) octets &key)
  #+abcl
  (let ((buffer (%jstatic "wrap" "java.nio.ByteBuffer" (%octets-to-jbytes octets))))
    (when (%ws-send connection 'send-binary
                    (lambda (ws)
                      (%ws-call ws "sendBinary" '("java.nio.ByteBuffer" "boolean")
                                buffer (java:make-immediate-object t :boolean))))
      octets))
  #-abcl
  (error 'unsupported-operation :operation 'send-binary))

(defmethod ping ((connection java-ws-connection) &optional payload &key)
  #+abcl
  (let ((buffer (%jstatic "wrap" "java.nio.ByteBuffer" (%octets-to-jbytes (or payload #())))))
    (when (%ws-send connection 'ping (lambda (ws) (%ws-call ws "sendPing" '("java.nio.ByteBuffer") buffer)))
      connection))
  #-abcl
  (progn (declare (ignore payload))
         (error 'unsupported-operation :operation 'ping)))

(defmethod close-connection ((connection java-ws-connection) &key (code 1000) reason)
  #+abcl
  (unless (java-ws-closed-p connection)
    (setf (java-ws-closed-p connection) t
          (ready-state connection) :closing)
    (ignore-errors
      (%ws-call (java-ws-websocket connection) "sendClose" '("int" "java.lang.String")
                (or code 1000) (or reason "")))
    (setf (ready-state connection) :closed))
  #-abcl
  (declare (ignore code reason))
  connection)
