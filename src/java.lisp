(in-package #:http-backend-java)

;;; Thin ABCL ↔ java.net.http helpers.

#-abcl
(eval-when (:compile-toplevel :load-toplevel :execute)
  (warn "http-backend-java: designed for ABCL (java.net.http)."))

#+abcl
(progn
  (defun %jcall (method obj &rest args)
    (apply #'java:jcall method obj args))

  (defun %jstatic (method class &rest args)
    (apply #'java:jstatic method class args))

  (defun %octets-to-jbytes (vec)
    "CL octet vector → Java byte[]."
    (let* ((v (coerce vec '(simple-array (unsigned-byte 8) (*))))
           (n (length v))
           (arr (java:jnew-array "byte" n)))
      (dotimes (i n)
        (let ((b (aref v i)))
          (setf (java:jarray-ref arr i)
                (if (> b 127) (- b 256) b))))
      arr))

  (defun %jbytes-to-octets (jarr)
    "Java byte[] → (simple-array (unsigned-byte 8) (*))."
    (let* ((n (java:jarray-length jarr))
           (out (make-array n :element-type '(unsigned-byte 8))))
      (dotimes (i n)
        (let ((b (java:jarray-ref jarr i)))
          (setf (aref out i) (logand b #xff))))
      out))

  (defun %headers-to-alist (jheaders)
    "java.net.http.HttpHeaders → alist of (downcase-name . value-string).
The map, set, iterator and lists are called through their public
interfaces: their classes are JDK-internal (ImmutableCollections$List12...),
and JCALL on those fails on Java 17+ without --add-opens java.base/java.util."
    (let* ((map (%jcall "map" jheaders))
           (keys (java:jcall (java:jmethod "java.util.Map" "keySet") map))
           (iter (java:jcall (java:jmethod "java.util.Set" "iterator") keys))
           (has-next (java:jmethod "java.util.Iterator" "hasNext"))
           (next (java:jmethod "java.util.Iterator" "next"))
           (map-get (java:jmethod "java.util.Map" "get" "java.lang.Object"))
           (size (java:jmethod "java.util.List" "size"))
           (list-get (java:jmethod "java.util.List" "get" "int"))
           (out nil))
      (loop while (java:jcall has-next iter)
            do (let* ((name0 (java:jcall next iter))
                      (name (string-downcase (princ-to-string name0)))
                      (vals (java:jcall map-get map name0))
                      (joined (format nil "~{~A~^, ~}"
                                      (loop for i below (java:jcall size vals)
                                            collect (java:jcall list-get vals i)))))
                 (push (cons name joined) out)))
      (nreverse out)))

  (defun %alist-to-ht (alist)
    (let ((ht (make-hash-table :test #'equal)))
      (dolist (pair alist ht)
        (setf (gethash (car pair) ht) (cdr pair)))))
) ; progn #+abcl
