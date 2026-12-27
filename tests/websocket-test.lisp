(in-package #:http-backend-java/tests)

;;; Sends on a closed WebSocket (#7), against a scripted server on localhost.

#+abcl
(defun %accept-key (key)
  "Sec-WebSocket-Accept for KEY (RFC 6455 4.2.2)."
  (java:jcall "encodeToString" (java:jstatic "getEncoder" "java.util.Base64")
              (java:jcall "digest" (java:jstatic "getInstance" "java.security.MessageDigest" "SHA-1")
                          (java:jcall "getBytes"
                                      (concatenate 'string key
                                                   "258EAFA5-E914-47DA-95CA-C5AB0DC85B11")
                                      "US-ASCII"))))

#+abcl
(defun %read-line (stream)
  (coerce (loop for octet = (read-byte stream)
                until (= octet 10)
                unless (= octet 13) collect (code-char octet))
          'string))

#+abcl
(defun %write-line (stream control &rest args)
  (loop for char across (apply #'format nil control args)
        do (write-byte (char-code char) stream))
  (write-byte 13 stream)
  (write-byte 10 stream))

#+abcl
(defun %write-octets (stream &rest octets)
  (dolist (octet octets) (write-byte octet stream))
  (finish-output stream))

#+abcl
(defun %handshake (stream)
  (let ((key nil))
    (loop for line = (%read-line stream)
          until (string= line "")
          do (when (eql 0 (search "sec-websocket-key: " line :test #'char-equal))
               (setf key (subseq line 19))))
    (%write-line stream "HTTP/1.1 101 Switching Protocols")
    (%write-line stream "Upgrade: websocket")
    (%write-line stream "Connection: Upgrade")
    (%write-line stream "Sec-WebSocket-Accept: ~A" (%accept-key key))
    (%write-line stream "")
    (finish-output stream)))

#+abcl
(defun %read-frame (stream)
  "One short masked frame. -> (opcode . octets)."
  (let* ((opcode (logand (read-byte stream) 15))
         (length (logand (read-byte stream) 127))
         (mask (loop repeat 4 collect (read-byte stream))))
    (cons opcode (loop for i below length
                       collect (logxor (read-byte stream) (nth (mod i 4) mask))))))

#+abcl
(defun %call-with-ws-server (script function
                             &key (client (ws-protocol:make-ws-client (make-java-backend))))
  "Call FUNCTION with a connection to a server that calls SCRIPT with its
stream after the handshake and then drops the TCP connection. -> the values of
FUNCTION and SCRIPT (its error if it had one)."
  (let* ((server (ext:make-server-socket 0))
         (seen nil)
         (thread (bordeaux-threads:make-thread
                  (lambda ()
                    (setf seen
                          (handler-case
                              (let* ((socket (ext:socket-accept server))
                                     (stream (ext:get-socket-stream
                                              socket :element-type '(unsigned-byte 8))))
                                ;; a frame that never comes fails the test
                                (java:jcall "setSoTimeout" socket 10000)
                                (unwind-protect (progn (%handshake stream)
                                                       (funcall script stream))
                                  (ext:socket-close socket)))
                            (error (c) c)))))))
    (unwind-protect
         (let ((value (funcall function
                               (ws-protocol:connect (ws-protocol:ws-client-backend client) client
                                                    (format nil "ws://127.0.0.1:~D/"
                                                            (java:jcall "getLocalPort" server))))))
           (bordeaux-threads:join-thread thread)
           (values value seen))
      (ext:server-socket-close server))))

#+abcl
(defun %wait-for (predicate)
  (loop repeat 100 thereis (funcall predicate) do (sleep 0.05)))

#+abcl
(defun %closed-p (connection)
  (eq :closed (ws-protocol:ready-state connection)))

#+abcl
(defun %refused (connection)
  "The operation each send on CONNECTION is refused for, or what it gave."
  (flet ((outcome (thunk)
           (handler-case (funcall thunk)
             (ws-protocol:ws-connection-closed (c)
               (and (eq connection (ws-protocol:ws-connection-closed-connection c))
                    (ws-protocol:ws-connection-closed-operation c))))))
    (list (outcome (lambda () (ws-protocol:send-text connection "a")))
          (outcome (lambda () (ws-protocol:send-binary connection #(1))))
          (outcome (lambda () (ws-protocol:ping connection))))))

#+abcl
(defparameter +all-refused+
  '(ws-protocol:send-text ws-protocol:send-binary ws-protocol:ping))

#+abcl
(deftest sends-arrive
  (multiple-value-bind (value frames)
      (%call-with-ws-server
       (lambda (stream) (loop repeat 3 collect (%read-frame stream)))
       (lambda (connection)
         (list (ws-protocol:send-text connection "hi")
               (ws-protocol:send-binary connection #(0 255))
               (eq connection (ws-protocol:ping connection #(7))))))
    (ok (equalp '("hi" #(0 255) t) value))
    (ok (equal '((1 104 105) (2 0 255) (9 7)) frames))))

#+abcl
(deftest send-after-a-local-close
  (%call-with-ws-server
   (lambda (stream) (%read-frame stream))
   (lambda (connection)
     (ws-protocol:close-connection connection)
     (ok (equal +all-refused+ (%refused connection)))
     (ok (null (handler-bind ((ws-protocol:ws-connection-closed #'continue))
                 (ws-protocol:send-text connection "a")))
         "CONTINUE drops the message"))))

#+abcl
(deftest send-after-the-peer-closed
  (testing "with a close frame, and nothing sent before"
    (%call-with-ws-server
     (lambda (stream)
       (%write-octets stream #x88 2 3 #xE8)
       (%read-frame stream))
     (lambda (connection)
       (ok (%wait-for (lambda () (%closed-p connection))))
       (ok (equal +all-refused+ (%refused connection))))))
  (testing "without one"
    (%call-with-ws-server
     (constantly nil)
     (lambda (connection)
       (ok (%wait-for (lambda () (%closed-p connection))))
       (ok (equal +all-refused+ (%refused connection)))))))

#+abcl
(deftest a-write-that-fails-is-signalled
  ;; the state may still be :OPEN when the write fails
  (%call-with-ws-server
   (constantly nil)
   (lambda (connection)
     (ok (eq :closed
             (handler-case (loop repeat 1000
                                 do (ws-protocol:send-text connection "a")
                                    (sleep 0.005))
               (ws-protocol:ws-connection-closed () :closed))))
     (ok (%closed-p connection)))))

#+abcl
(deftest a-refused-payload-does-not-close
  (%call-with-ws-server
   (lambda (stream) (%read-frame stream))
   (lambda (connection)
     (ok (eq :refused
             (handler-case (ws-protocol:ping connection (make-array 126 :initial-element 0))
               (ws-protocol:ws-connection-closed () :closed)
               (ws-protocol:ws-error (c) (and (ws-protocol:ws-error-cause c) :refused)))))
     (ok (eq :open (ws-protocol:ready-state connection)))
     (ok (ws-protocol:send-text connection "a")))))

#+abcl
(deftest messages-arrive-without-a-send
  (let ((got '()))
    (%call-with-ws-server
     (lambda (stream)
       (%read-frame stream)
       (loop for char in '(97 98 99) do (%write-octets stream #x81 1 char))
       ;; the handler answers each from the listener's thread
       (loop repeat 3 do (%read-frame stream)))
     (lambda (connection)
       (ws-protocol:on-event connection :message
                             (lambda (text)
                               (push text got)
                               (ws-protocol:send-text connection text)))
       (ws-protocol:send-text connection "go")
       (ok (%wait-for (lambda () (= 3 (length got)))))))
    (ok (equal '("a" "b" "c") (reverse got)))))

#+abcl
(deftest messages-before-the-handler-are-kept
  (let ((got '()))
    (%call-with-ws-server
     (lambda (stream)
       (loop for char in '(97 98) do (%write-octets stream #x81 1 char))
       (%read-frame stream))
     (lambda (connection)
       (sleep 0.3)
       (ws-protocol:on-event connection :message (lambda (text) (push text got)))
       (ok (%wait-for (lambda () (= 2 (length got)))))
       (ws-protocol:send-text connection "bye")))
    (ok (equal '("a" "b") (reverse got)))))

#+abcl
(defun %write-message (stream opcode octets)
  "One unmasked frame with a 64-bit length."
  (write-byte (+ #x80 opcode) stream)
  (write-byte 127 stream)
  (loop for shift from 56 downto 0 by 8
        do (write-byte (ldb (byte 8 shift) (length octets)) stream))
  (write-sequence octets stream)
  (finish-output stream))

#+abcl
(deftest long-and-split-messages-arrive-whole
  (let ((text (make-string 100000 :initial-element (code-char 233)))
        (octets (coerce (loop for i below 100000 collect (mod i 251))
                        '(simple-array (unsigned-byte 8) (*))))
        (got '()))
    (%call-with-ws-server
     (lambda (stream)
       (%write-message stream 1 (babel:string-to-octets text :encoding :utf-8))
       (%write-message stream 2 octets)
       ;; "a" and "b" in two frames
       (%write-octets stream #x01 1 97 #x80 1 98)
       (%read-frame stream))
     (lambda (connection)
       (ws-protocol:on-event connection :message (lambda (message) (push message got)))
       (%wait-for (lambda () (= 3 (length got))))
       (ws-protocol:send-text connection "bye")))
    (ok (= 3 (length got)))
    (destructuring-bind (&optional split binary long) got
      (ok (equal "ab" split))
      (ok (equalp octets binary) "binary")
      (ok (equal text long) "text"))))

#+abcl
(deftest a-message-over-the-limit-closes
  (let ((failure nil) (backend (make-java-backend)))
    (multiple-value-bind (value frame)
        (%call-with-ws-server
         (lambda (stream)
           (%write-octets stream #x81 3 97 98 99 #x81 4 97 98 99 100)
           (%read-frame stream))
         (lambda (connection)
           (ws-protocol:on-event connection :error (lambda (c) (setf failure c)))
           (ws-protocol:on-event connection :message #'identity)
           (prog1 (%wait-for (lambda () failure))
             (ok (%closed-p connection))))
         :client (ws-protocol:make-ws-client backend :max-message-octets 3))
      (ok value)
      (ok (typep failure 'ws-protocol:ws-protocol-error))
      (ok (equal '(8 3 #xF0) frame) "close 1008"))))

#+abcl
(deftest sends-from-several-threads
  (multiple-value-bind (failures frames)
      (%call-with-ws-server
       (lambda (stream) (loop repeat 80 collect (%read-frame stream)))
       (lambda (connection)
         (let ((threads (loop repeat 8
                              collect (bordeaux-threads:make-thread
                                       (lambda ()
                                         (handler-case
                                             (loop repeat 10
                                                   do (ws-protocol:send-text connection "a")
                                                   finally (return nil))
                                           (error (c) c)))))))
           (remove nil (mapcar #'bordeaux-threads:join-thread threads)))))
    (ok (null failures))
    (ok (equal (loop repeat 80 collect '(1 97)) frames))))
