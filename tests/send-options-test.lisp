(in-package #:http-backend-java/tests)

;;; :TIMEOUT, :RETRY and :ACCEPT-ENCODING (#12), against a scripted server on
;;; localhost.

#+abcl
(defun %serve (server answers record)
  "One connection per answer: a status, or :HANG for no answer at all.
   RECORD gets each request head, a list of lines."
  (dolist (answer answers)
    (let* ((socket (ext:socket-accept server))
           (stream (ext:get-socket-stream socket :element-type 'character)))
      (funcall record (loop for line = (string-right-trim '(#\Return)
                                                          (read-line stream nil ""))
                            until (string= line "")
                            collect line))
      (unless (eq answer :hang)
        (format stream "HTTP/1.1 ~D X~C~CContent-Length: 2~C~CConnection: close~C~C~C~Cok"
                answer #\Return #\Newline #\Return #\Newline
                #\Return #\Newline #\Return #\Newline)
        (finish-output stream)
        (ext:socket-close socket)))))

#+abcl
(defun %call-with-server (answers function)
  "Call FUNCTION with the server's URL. → its value and the request heads."
  (let* ((server (ext:make-server-socket 0))
         (heads '())
         (thread (bordeaux-threads:make-thread
                  (lambda ()
                    (ignore-errors ; the accept that the close below ends
                     (%serve server answers (lambda (head) (push head heads))))))))
    (unwind-protect
         (let ((value (funcall function
                               (format nil "http://127.0.0.1:~D/"
                                       (java:jcall "getLocalPort" server)))))
           (values value (reverse heads)))
      (ext:server-socket-close server)
      (bordeaux-threads:join-thread thread))))

#+abcl
(defun %get-status (url &rest options)
  "→ the status, or the type of the HTTP-ERROR."
  (let ((backend (make-java-backend)))
    (handler-case
        (response-status (send backend (make-http-client backend)
                               (apply #'make-http-request :url url options)))
      (http-error (c) (type-of c)))))

#+abcl
(deftest timeout-ends-a-request-without-answer
  (testing "send"
    (ok (eq 'http-timeout-error
            (%call-with-server '(:hang)
                               (lambda (url) (%get-status url :timeout 1))))))
  (testing "send-async"
    (ok (typep (%call-with-server
                '(:hang)
                (lambda (url)
                  (let ((backend (make-java-backend)) (failure nil))
                    (send-async backend (make-http-client backend)
                                (make-http-request :url url :timeout 1)
                                :error-callback (lambda (c) (setf failure c)))
                    (loop repeat 100 until failure do (sleep 0.1))
                    failure)))
               'http-timeout-error))))

#+abcl
(deftest retry-policy-is-followed
  (flet ((attempts (answers &rest options)
           (multiple-value-bind (status heads)
               (%call-with-server
                answers
                (lambda (url)
                  (apply #'%get-status url
                         :retry (make-http-retry :total 2 :backoff-factor 0)
                         options)))
             (list status (length heads)))))
    (ok (equal '(200 2) (attempts '(503 200))) "503 is a retry status")
    (ok (equal '(200 2) (attempts '(:hang 200) :timeout 1)) "GET, timed out")
    (ok (equal '(http-timeout-error 1) (attempts '(:hang) :method :post :timeout 1))
        "POST, timed out: sent once")))

#+abcl
(deftest accept-encoding-is-sent
  (let ((heads (nth-value 1 (%call-with-server
                             '(200)
                             (lambda (url)
                               (%get-status url :accept-encoding '(:gzip :br)))))))
    (ok (find "accept-encoding: gzip,br" (first heads) :test #'string-equal))))

#+abcl
(deftest refused-connection-is-an-http-connection-error
  (let ((port (let ((server (ext:make-server-socket 0)))
                (prog1 (java:jcall "getLocalPort" server)
                  (ext:server-socket-close server)))))
    (ok (eq 'http-connection-error
            (%get-status (format nil "http://127.0.0.1:~D/" port))))))

#+abcl
(defun %sent-values (name client-headers request-headers &rest options)
  "The values of header NAME on the wire, in order."
  (let* ((backend (make-java-backend))
         (client (make-http-client backend :headers client-headers))
         (heads (nth-value 1 (%call-with-server
                              '(200)
                              (lambda (url)
                                (send backend client
                                      (apply #'make-http-request :url url :headers request-headers
                                             options))))))
         (prefix (concatenate 'string name ":")))
    (loop for line in (rest (first heads))
          when (and (>= (length line) (length prefix))
                    (string-equal prefix (subseq line 0 (length prefix))))
            collect (string-trim " " (subseq line (length prefix))))))

;;; #9. The cases of http-protocol's tests/fixtures/user-agent-python.sexp:
;;; what requests 2.34.2 sends. HttpClient has no way to leave User-Agent out:
;;; without one it writes its own, so a removed one is sent empty.
#+abcl
(deftest-parametrize user-agent-as-in-python-requests
    ((client request sent)
     :rows '((:absent :absent (:default))
             ("mine/1" :absent ("mine/1"))
             (:absent "req/2" ("req/2"))
             ("mine/1" "req/2" ("req/2"))
             (:absent nil (""))
             (nil :absent (""))
             ("mine/1" nil ("")))
     :ids '("default" "client-sets" "request-sets" "request-overrides-client"
            "request-removes" "client-removes" "request-removes-client"))
  (flet ((headers (name value)
           (unless (eq value :absent) (list (cons name value)))))
    (ok (equal (substitute *default-user-agent* :default sent)
               (%sent-values "User-Agent" (headers "User-Agent" client)
                             (headers "user-agent" request))))))

#+abcl
(deftest request-headers-replace-client-headers
  (ok (equal '("req/b") (%sent-values "Accept" '(("Accept" . "client/a")) '(("ACCEPT" . "req/b"))))
      "the same name in any case")
  (ok (equal '() (%sent-values "X-Token" '(("X-Token" . "t")) '(("x-token" . nil))))
      "NIL removes")
  (ok (equal '("1" "2") (%sent-values "X-A" '(("X-A" . "0")) '(("X-A" . 1) ("X-A" . 2))))
      "repeated names of the request are kept")
  (ok (= 1 (length (%sent-values "Content-Type" '()
                                 '(("Content-Type" . "application/x-www-form-urlencoded"))
                                 :method :post :form-data '(("a" . "1")))))
      "one Content-Type, the caller's and the body's"))
