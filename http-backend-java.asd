(defsystem "http-backend-java"
  :version "0.1.5"
  :description "Java HttpClient + WebSocket backends for http-protocol / ws-protocol (ABCL)"
  :author "Nikolai Matiushev"
  :license "MIT"
  :depends-on ((:version "http-protocol" "0.14.0")
               (:version "ws-protocol" "0.8.0")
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
  :depends-on ("http-backend-java" (:version "rove" "0.15.1") (:version "rove-fixtures" "0.1.2") "bordeaux-threads")
  :pathname "tests"
  :serial t
  :components ((:file "package")
               (:file "backend-test")
               (:file "send-options-test")
               (:file "websocket-test"))
  :perform (test-op (o c)
             (unless (symbol-call :rove :run c)
               (error "tests failed for ~A" (component-name c)))))
