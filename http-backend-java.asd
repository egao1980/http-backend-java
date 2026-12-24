(defsystem "http-backend-java"
  :version "0.1.2"
  :description "Java HttpClient + WebSocket backends for http-protocol / ws-protocol (ABCL)"
  :author "Nikolai Matiushev"
  :license "MIT"
  :depends-on ("http-protocol"
               "ws-protocol"
               "quri"
               "babel"
               "alexandria"
               "bordeaux-threads")
  :serial t
  :pathname "src"
  :components ((:file "package")
               (:file "java")
               (:file "backend")
               (:file "websocket"))
  :in-order-to ((test-op (test-op "http-backend-java/tests")))
  :properties
  (:cl-repo (:provides ("http-backend-java"))))

(defsystem "http-backend-java/tests"
  :depends-on ("http-backend-java" (:version "rove" "0.15.1") (:version "rove-fixtures" "0.1.2"))
  :pathname "tests"
  :serial t
  :components ((:file "package")
               (:file "backend-test"))
  :perform (test-op (o c)
             (unless (symbol-call :rove :run c)
               (error "tests failed for ~A" (component-name c)))))
