;;;; t/core-test.lisp
(in-package #:cl-vulkan-kit/test)

(defmacro with-function-definition ((name function) &body body)
  `(let ((original (symbol-function ',name)))
     (unwind-protect
          (progn
            (setf (symbol-function ',name) ,function)
            ,@body)
       (setf (symbol-function ',name) original))))

(describe "public API"
 (it "reports its release version" (expect (library-version) :to-equal "0.1.0"))
 (it "exposes the Vulkan lifecycle"
  (expect (subtypep 'cl-vulkan-kit-error 'error) :to-be t)
  (expect (fboundp 'create-instance) :to-be-truthy)
  (expect (fboundp 'destroy-instance) :to-be-truthy)
  (expect (fboundp 'physical-devices) :to-be-truthy)
  (expect (macro-function 'with-instance) :to-be-truthy)))

(describe "result handling"
 (it "accepts successful and incomplete Vulkan results"
  (expect (check-vk-result 0 "test") :to-equal :success)
  (expect (check-vk-result 5 "test") :to-equal :incomplete))
 (it "signals a typed error for failed results"
  (let ((condition (handler-case (check-vk-result -1 "test") (vulkan-call-failed (c) c))))
   (expect (typep condition 'vulkan-call-failed) :to-be t)
   (expect (vulkan-call-failed-result condition) :to-equal :error-out-of-host-memory)))
 (it "returns an empty device list without a second query"
  (let ((calls 0))
   (with-function-definition (cl-vulkan-kit::%physical-devices
    (lambda (instance count devices) (declare (ignore instance devices)) (incf calls) (setf (sb-alien:deref count) 0) :success))
    (expect (physical-devices nil) :to-equal nil)
    (expect calls :to-equal 1))))
 (it "bounds devices by allocated capacity"
  (let ((decoded 0))
   (expect
    (cl-vulkan-kit::vk-enumerate sb-alien:system-area-pointer
     (lambda (count) (setf (sb-alien:deref count) 1))
     (lambda (count devices) (setf (sb-alien:deref devices 0) (sb-sys:int-sap 11) (sb-alien:deref count) 2))
     (lambda (element) (incf decoded) (when (> decoded 1) (error "decoded beyond capacity")) (sb-sys:sap-int (sb-alien:deref element))))
    :to-equal '(11))
   (expect decoded :to-equal 1)))
 (it "signals non-incomplete enumeration failures"
  (let ((calls 0))
    (with-function-definition (cl-vulkan-kit::%physical-devices
      (lambda (instance count devices)
        (declare (ignore instance))
        (incf calls)
        (if (sb-sys:sap= (sb-alien:alien-sap devices) (sb-sys:int-sap 0))
            (progn (setf (sb-alien:deref count) 1) :success)
            (check-vk-result -1 "vkEnumeratePhysicalDevices"))))
      (let ((condition (handler-case (physical-devices nil) (vulkan-call-failed (c) c))))
        (expect calls :to-equal 2)
        (expect (typep condition 'vulkan-call-failed) :to-be t)
        (expect (vulkan-call-failed-result condition) :to-equal :error-out-of-host-memory))))))

(describe "resource lifecycle" (it "reports instance creation failures as Vulkan errors"
  (let ((condition (handler-case (create-instance :enabled-layer-names (list "VK_LAYER_this_does_not_exist"))
                     (vulkan-call-failed (c) c))))
    (expect (typep condition 'vulkan-call-failed) :to-be t)
    (expect (vulkan-call-failed-result condition) :to-equal :error-layer-not-present)))
 (it "creates and destroys an instance through the foreign boundary"
  (let ((instance (create-instance :application-name "test" :application-version 2 :engine-name "test-engine" :engine-version 3 :api-version (vk-make-api-version 1 0))))
   (expect instance :to-be-truthy)
   (expect (destroy-instance instance) :to-be nil)))
 (it "destroys an instance when the body signals"
  (let ((destroyed nil))
   (with-function-definition (cl-vulkan-kit:create-instance (lambda (&rest options) (declare (ignore options)) :instance))
    (with-function-definition (cl-vulkan-kit:destroy-instance (lambda (instance) (setf destroyed instance)))
     (handler-case (with-instance (instance) instance (error "body failure")) (error () nil))
     (expect destroyed :to-equal :instance)))))
 (it "returns the body value and destroys a successful instance scope"
  (let ((destroyed nil))
   (with-function-definition (cl-vulkan-kit:create-instance (lambda (&rest options) (declare (ignore options)) :instance))
    (with-function-definition (cl-vulkan-kit:destroy-instance (lambda (instance) (setf destroyed instance)))
     (expect (with-instance (instance) instance :success) :to-equal :success)
     (expect destroyed :to-equal :instance)))))
 (it "preserves the created handle through destruction"
  (let ((destroyed nil))
   (with-function-definition (cl-vulkan-kit::load-vulkan-loader (lambda () nil))
    (with-function-definition (cl-vulkan-kit::%instance-extension-available-p (lambda (name) (declare (ignore name)) nil))
     (with-function-definition (cl-vulkan-kit::%vk-create-instance
      (lambda (info allocator result)
       (declare (ignore info allocator))
       (setf (sb-alien:deref result) (sb-sys:int-sap 42))
       :success))
      (with-function-definition (cl-vulkan-kit::vk-build-instance-dispatch-table
       (lambda (handle resolver) (declare (ignore handle resolver)) (make-hash-table)))
       (with-function-definition (cl-vulkan-kit::%destroy-instance
        (lambda (instance allocator) (declare (ignore allocator)) (setf destroyed instance) nil))
        (let ((instance (create-instance)))
         (expect (sb-sys:sap-int (cl-vulkan-kit::%vk-instance-handle instance)) :to-equal 42)
         (expect (destroy-instance instance) :to-be nil)
         (expect (eq destroyed instance) :to-be t))))))))))

(describe "loader and instance scope"
 (it "reports the loaded system version" (expect (library-version) :to-equal (asdf:component-version (asdf:find-system "cl-vulkan-kit"))))
 (it "loads an initially absent loader"
  (let ((cl-vulkan-kit::*vulkan-loader-loaded-p* nil))
   (cl-vulkan-kit::load-vulkan-loader)
   (expect cl-vulkan-kit::*vulkan-loader-loaded-p* :to-be t)))
 (it "keeps an already loaded loader loaded"
  (let ((cl-vulkan-kit::*vulkan-loader-loaded-p* t))
   (cl-vulkan-kit::load-vulkan-loader)
   (expect cl-vulkan-kit::*vulkan-loader-loaded-p* :to-be t)))
 (it "supports the instance scope macro"
  (let ((destroyed nil))
   (with-function-definition (cl-vulkan-kit:create-instance (lambda (&rest options) (declare (ignore options)) :instance))
    (with-function-definition (cl-vulkan-kit:destroy-instance (lambda (instance) (setf destroyed instance)))
     (expect (with-instance (instance) instance :macro-value) :to-equal :macro-value)
     (expect destroyed :to-equal :instance))))))
