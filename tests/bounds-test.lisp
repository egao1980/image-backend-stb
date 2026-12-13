(in-package #:image-backend-stb/tests)

;;; image-backend-stb#7: the generics called directly, with images the
;;; protocol would refuse. Every case signals before the native call.

(defun %raw-image (width height format count)
  "An IMAGE whose pixel vector has COUNT octets, whatever its size says."
  (img:make-image :width width :height height :format format
                  :pixels (make-array count :element-type '(unsigned-byte 8)
                                            :initial-element 128)))

(defun %condition (thunk)
  "The IMG:IMAGE-ERROR THUNK signals, or NIL when it returns."
  (handler-case (progn (funcall thunk) nil)
    (img:image-error (e) e)))

(defparameter +backend+ (make-instance 'stb:stb-backend))

(deftest encode-refuses-short-pixels
  "A pixel vector shorter than width × height × channels never reaches stb."
  (dolist (format '(:png :jpeg :bmp :tga))
    (let ((e (%condition (lambda ()
                           (img:backend-encode +backend+ (%raw-image 64 64 :rgba 4) format)))))
      (ok (typep e 'img:image-corrupt) (format nil "~(~a~): image-corrupt" format))
      (ok (and e (eq +backend+ (img:image-error-backend e))
               (stringp (img:image-error-cause e)))
          (format nil "~(~a~): backend and cause kept" format)))))

(deftest encode-refuses-mismatched-pixels
  "Too many octets, a channel mismatch, and a product that wraps in 64 bits."
  (flet ((refused (image what)
           (ok (typep (%condition (lambda () (img:backend-encode +backend+ image :png)))
                      'img:image-corrupt)
               what)))
    (refused (%raw-image 4 4 :gray 17) "one octet too many")
    (refused (%raw-image 8 8 :rgba (* 8 8 3)) "RGB-sized pixels for an RGBA image")
    (refused (%raw-image 8 8 :gray (* 8 8 2)) "gray-alpha-sized pixels for a gray image")
    ;; 2^62 × 4 × 4 = 2^66, which is 0 modulo 2^64: equal to the length in
    ;; wrapping arithmetic.
    (refused (%raw-image (expt 2 62) 4 :rgba 0) "a size that wraps to 0 in 64 bits")
    (refused (%raw-image (expt 2 32) (expt 2 32) :gray 0) "2^32 × 2^32, 0 in 64 bits")))

(deftest encode-refuses-empty-and-huge-sides
  "Sides outside 1 … 2^31 - 1 are refused before stb."
  (ok (typep (%condition (lambda () (img:backend-encode +backend+ (%raw-image 0 5 :rgb 0) :png)))
             'img:image-encode-error)
      "0 × 5: image-encode-error")
  (ok (typep (%condition (lambda () (img:backend-encode +backend+ (%raw-image 5 0 :rgb 0) :jpeg)))
             'img:image-encode-error)
      "5 × 0: image-encode-error")
  (ok (typep (%condition (lambda ()
                           (img:backend-encode +backend+ (%raw-image (expt 2 40) 0 :gray 0) :png)))
             'img:image-encode-error)
      "2^40 × 0: image-encode-error"))

(deftest encode-still-works
  "A consistent image encodes as before when called directly."
  (let ((octets (img:backend-encode +backend+ (%raw-image 3 2 :rgb 18) :png)))
    (ok (and (typep octets '(simple-array (unsigned-byte 8) (*)))
             (equalp (img:image-pixels (img:decode-image octets)) (img:image-pixels (%raw-image 3 2 :rgb 18))))
        "round trip")))

(deftest resize-refuses-bad-input
  "The input image is checked before pinning, for the filters stb serves."
  (dolist (filter '(:bilinear :bicubic))
    (flet ((resize (image) (%condition (lambda () (img:backend-resize +backend+ image 4 4 :filter filter)))))
      (ok (typep (resize (%raw-image 64 64 :rgba 4)) 'img:image-corrupt)
          (format nil "~(~a~): short pixels" filter))
      (ok (typep (resize (%raw-image 8 8 :rgba (* 8 8 3))) 'img:image-corrupt)
          (format nil "~(~a~): channel mismatch" filter))
      (ok (typep (resize (%raw-image (expt 2 62) 4 :rgba 0)) 'img:image-corrupt)
          (format nil "~(~a~): wrapping product" filter))
      (ok (typep (resize (%raw-image 0 0 :rgb 0)) 'img:image-invalid-argument)
          (format nil "~(~a~): empty image" filter))
      (ok (typep (resize 42) 'img:image-invalid-argument)
          (format nil "~(~a~): not an image" filter)))))

(deftest resize-refuses-bad-output-sides
  "Output sides: positive integers within *image-limits* and the C int range."
  (let ((src (%raw-image 4 4 :rgb 48)))
    (flet ((resize (w h) (%condition (lambda () (img:backend-resize +backend+ src w h :filter :bilinear)))))
      (loop for (w h) in '((0 3) (3 0) (-1 3) (3 -7) (1.5 3) (nil 3) (3 "4"))
            do (let ((e (resize w h)))
                 (ok (and (typep e 'img:image-invalid-argument)
                          (eq :resize (img:image-invalid-argument-operation e)))
                     (format nil "~s × ~s: image-invalid-argument" w h))))
      (ok (typep (resize 100000 3) 'img:image-limit-exceeded) "width over *image-limits*")
      (ok (typep (resize (expt 2 40) (expt 2 40)) 'img:image-limit-exceeded) "2^40 × 2^40")
      (let ((img:*image-limits* (img:make-image-limits :unlimited t)))
        (let ((e (resize 50000 50000)))
          (ok (and (typep e 'img:image-limit-exceeded)
                   (eql (expt 2 30) (img:image-limit-exceeded-allowed e)))
              "unlimited: still at most 2^30 octets for stb"))
        (ok (typep (resize (expt 2 31) 1) 'img:image-limit-exceeded)
            "unlimited: a side beyond C int")))))

(deftest decode-refuses-non-octets
  "Decode and probe take only simple octet vectors: a bit vector or a T vector
  is not N bytes of memory."
  (dolist (input (list (make-array 4096 :element-type 'bit :initial-element 1)
                       (make-array 64 :initial-element 0)
                       (make-array 64 :element-type '(unsigned-byte 8) :adjustable t)))
    (ok (typep (%condition (lambda () (img:backend-decode +backend+ :png input))) 'img:image-corrupt)
        (format nil "decode ~s" (type-of input)))
    (ok (typep (%condition (lambda () (img:backend-probe +backend+ :png input))) 'img:image-corrupt)
        (format nil "probe ~s" (type-of input)))))
