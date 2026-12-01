from PyObjCTools.TestSupport import TestCase

import KernelManagement
import objc


class TestKernelManagement(TestCase):
    def test_constants(self):
        self.assertIsInstance(KernelManagement.KernelManagementVersionNumber, float)
        self.assertIsInstance(KernelManagement.KernelManagementVersionString, bytes)

        self.assertIsInstance(KernelManagement.OSKernelManagementErrorDomain, str)

    def test_deprecated(self):
        if objc.__version__.split(".")[0] >= "14":
            self.fail("Remove the KernelManagement bindings for PyObjC 14")


class TestCallableMetadata(TestCase):
    def test_callable_metadata_is_sane(self):
        self.assertCallableMetadataIsSane(KernelManagement)
