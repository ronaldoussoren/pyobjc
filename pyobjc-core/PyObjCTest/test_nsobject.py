import objc
import os
import tempfile

# from objc import super
from PyObjCTools.TestSupport import TestCase, NoObjCClass
from PyObjCTest.helpernsobject import (
    OC_AllocRaises,
    OC_AllocNil,
    OC_RefcountRaises,
    OC_CustomMethods,
)
from objc import super  # noqa: A004

NSObject = objc.lookUpClass("NSObject")

objc.registerMetaDataForSelector(
    b"OC_AllocRaises", b"invokeAlloc:", {"retval": {"already_retained": True}}
)
objc.registerMetaDataForSelector(
    b"OC_AllocRaises", b"invokeAllocWithZone:", {"retval": {"already_retained": True}}
)


class SomeException(Exception):
    pass


class Py_AllocRaises(NSObject):
    @classmethod
    def alloc(cls):
        raise SomeException("alloc")


class Py_AllocWithZoneRaises(NSObject):
    @classmethod
    def allocWithZone_(cls, zone):
        raise SomeException("allocWithZone")


class Py_RefCountRaises(NSObject):
    def init(self):
        self.scenario = 0
        return self

    # XXX: For some reason super() doesn't work
    #      to resolve these methods, to be fixed...
    def alloc(cls):
        return super().alloc()

    def retain(self):
        if self.scenario == 1:
            self.scenario = 0
            raise SomeException("retain")
        elif self.scenario == 4:
            self.scenario = 0
            return NoObjCClass()
        r = super().retain()
        return r

    def release(self):
        if self.scenario == 2:
            self.scenario = 0
            raise SomeException("release")
        elif self.scenario == 5:
            self.scenario = 0
            return 1
        r = super().release()
        return r

    def dealloc(self):
        if self.scenario == 3:
            self.scenario = 0
            raise SomeException("dealloc")
        r = super().dealloc()
        return r


class Py_DeallocReturns(NSObject):
    def dealloc(self):
        super().dealloc()
        return 42


class OC_WithProperty(NSObject):
    @property
    def value(self):
        return self._value + 4

    def init(self):
        self = super().init()
        if self is None:
            return None

        self._value = 9
        return self

    @property
    def value2(self):
        return self._value * 2

    @value2.setter
    def value2(self):
        raise RuntimeError("cannot set")


class Py_WithProperty:
    def __init__(self):
        self._value = 9

    @property
    def value(self):
        return self._value + 4

    @property
    def value2(self):
        return self._value * 2

    @value2.setter
    def value2(self):
        raise RuntimeError("cannot set")


class TestNSObjectSupport(TestCase):
    def test_invalid_alloc(self):
        with self.assertRaisesRegex(TypeError, ".*expected no arguments, got 1"):
            NSObject.alloc(42)

    def test_invalid_allocWithZone(self):
        with self.assertRaisesRegex(TypeError, ".*expected 1 arguments, got 2"):
            NSObject.allocWithZone_(42, 0)

        with self.assertRaisesRegex(ValueError, "depythonifying 'pointer', got 'int'"):
            NSObject.allocWithZone_(42)

    def test_invalid_cls(self):
        with self.assertRaisesRegex(
            TypeError, "Expecting subclass of NSObject as self, got 42"
        ):
            type(NSObject).__dict__["alloc"](42)

    def test_alloc_raises(self):
        with self.assertRaisesRegex(objc.error, "SomeException - Some Reason"):
            OC_AllocRaises.alloc().init()

        imp = OC_AllocRaises.methodForSelector_("alloc")

        with self.assertRaisesRegex(objc.error, "SomeException - Some Reason"):
            imp(OC_AllocRaises)

    def test_allocWithZone_raises(self):
        with self.assertRaisesRegex(objc.error, "SomeException - Some Reason"):
            OC_AllocRaises.allocWithZone_(None).init()

        imp = OC_AllocRaises.methodForSelector_("allocWithZone:")

        with self.assertRaisesRegex(objc.error, "SomeException - Some Reason"):
            imp(OC_AllocRaises, None)

    def test_alloc_returns_nil(self):
        self.assertIs(OC_AllocNil.alloc(), None)

        imp = OC_AllocNil.methodForSelector_("alloc")
        self.assertIs(imp(OC_AllocNil), None)

    def test_allocWithZone_returns_nil(self):
        self.assertIs(OC_AllocNil.allocWithZone_(None), None)

        imp = OC_AllocNil.methodForSelector_("allocWithZone:")
        self.assertIs(imp(OC_AllocNil, None), None)

    def test_invalid_dealloc(self):
        o = NSObject.alloc().init()
        with self.assertRaisesRegex(TypeError, ".*expected no arguments, got 1"):
            o.dealloc(42)

    def test_dealloc_returns_value(self):
        o = Py_DeallocReturns.alloc().init()
        orig = os.dup(2)

        with tempfile.TemporaryFile() as stream:
            os.dup2(stream.fileno(), 2)
            try:
                del o

            finally:
                os.dup2(orig, 2)

            stream.seek(0)
            capture = stream.read().decode()

        self.assertIn("dealloc should return None, returned instance of int", capture)

    def test_invalid_retain(self):
        o = NSObject.alloc().init()
        with self.assertRaisesRegex(TypeError, ".*expected no arguments, got 1"):
            o.retain(42)

    def test_invalid_release(self):
        o = NSObject.alloc().init()
        with self.assertRaisesRegex(TypeError, ".*expected no arguments, got 1"):
            o.release(42)

    def test_retain_release(self):
        o = NSObject.alloc().init()
        start = o.retainCount()

        o.retain()
        self.assertEqual(o.retainCount(), start + 1)

        return

        o.release()
        self.assertEqual(o.retainCount(), start)

        imp_ret = o.methodForSelector_("retain")
        imp_rel = o.methodForSelector_("release")

        imp_ret(o)
        self.assertEqual(o.retainCount(), start + 1)

        imp_rel(o)
        self.assertEqual(o.retainCount(), start)

        # Note: the code below just tests error paths and
        # is not in any way representative of normal code.

        o = OC_RefcountRaises.alloc().init()

        o.setScenario_(1)
        with self.assertRaisesRegex(objc.error, "SomeException - Some Reason"):
            o.retain()

        imp = o.methodForSelector_("retain")
        o.setScenario_(1)
        with self.assertRaisesRegex(objc.error, "SomeException - Some Reason"):
            imp(o)

        o.setScenario_(2)
        with self.assertRaisesRegex(objc.error, "SomeException - Some Reason"):
            o.release()

        imp = o.methodForSelector_("release")
        o.setScenario_(2)
        with self.assertRaisesRegex(objc.error, "SomeException - Some Reason"):
            imp(o)

        o.setScenario_(3)
        orig = os.dup(2)

        with tempfile.TemporaryFile() as stream:
            os.dup2(stream.fileno(), 2)
            try:
                del o

            finally:
                os.dup2(orig, 2)

            stream.seek(0)
            capture = stream.read().decode()

        self.assertIn("Exception during dealloc of proxy: Some Reason", capture)

        # XXX: Not sure why, but calling o.dealloc() before  'with tempfile...'
        #      causes a crash.
        o = OC_RefcountRaises.alloc().init()
        o.setScenario_(3)
        with self.assertRaisesRegex(objc.error, "SomeException - Some Reason"):
            o.dealloc()

        o = OC_RefcountRaises.alloc().init()
        o.setScenario_(3)
        imp = o.methodForSelector_(b"dealloc")
        with self.assertRaisesRegex(objc.error, "SomeException - Some Reason"):
            imp(o)

    def test_python_alloc_raises(self):
        with self.assertRaisesRegex(SomeException, "alloc"):
            OC_AllocRaises.invokeAlloc_(Py_AllocRaises)

    def test_python_allocWithZone_raises(self):
        with self.assertRaisesRegex(SomeException, "allocWithZone"):
            OC_AllocRaises.invokeAllocWithZone_(Py_AllocWithZoneRaises)

    def test_python_alloc(self):
        count = 0

        class Py_AllocPasses(NSObject):
            @classmethod
            def alloc(cls):
                nonlocal count
                count += 1
                return super().alloc()

        v = OC_AllocRaises.invokeAlloc_(Py_AllocPasses).init()
        self.assertIsInstance(v, Py_AllocPasses)
        self.assertEqual(count, 1)

    def test_python_allocWithZone(self):
        count = 0

        class Py_AllocWithZonePasses(NSObject):
            @classmethod
            def allocWithZone_(cls, zone):
                nonlocal count
                count += 1
                return super().allocWithZone_(zone)

        v = OC_AllocRaises.invokeAllocWithZone_(Py_AllocWithZonePasses).init()
        self.assertIsInstance(v, Py_AllocWithZonePasses)
        self.assertEqual(count, 1)

    def test_alloc_returns_invalid(self):
        class Py_AllocReturnsInvalid(NSObject):
            def alloc(cls):
                return NoObjCClass()

        with self.assertRaisesRegex(TypeError, "Cannot proxy"):
            OC_AllocRaises.invokeAlloc_(Py_AllocReturnsInvalid).init()

    def test_allocWithZone_returns_invalid(self):
        class Py_AllocWithZoneReturnsInvalid(NSObject):
            def allocWithZone_(cls, zone):
                return NoObjCClass()

        with self.assertRaisesRegex(TypeError, "Cannot proxy"):
            OC_AllocRaises.invokeAlloc_(Py_AllocWithZoneReturnsInvalid).init()

    def test_python_retain_release(self):
        obj = Py_RefCountRaises.alloc().init()

        obj.retain()
        obj.release()

        obj.scenario = 1
        with self.assertRaisesRegex(SomeException, "retain"):
            OC_AllocRaises.invoke_on_(b"retain", obj)

        obj.scenario = 2
        with self.assertRaisesRegex(SomeException, "release"):
            OC_AllocRaises.invoke_on_(b"release", obj)

        obj.scenario = 4
        with self.assertRaisesRegex(TypeError, "proxy"):
            OC_AllocRaises.invoke_on_(b"retain", obj)

        obj.scenario = 5
        with self.assertRaisesRegex(TypeError, "release should return None"):
            OC_AllocRaises.invoke_on_(b"release", obj)

        orig = os.dup(2)
        obj.scenario = 3
        with tempfile.TemporaryFile() as stream:
            os.dup2(stream.fileno(), 2)
            try:
                del obj

            finally:
                os.dup2(orig, 2)

            stream.seek(0)
            capture = stream.read().decode()

        self.assertIn("Exception during dealloc of proxy: ", capture)
        self.assertIn("PyObjCTest.test_nsobject.SomeException", capture)

    def test_getting_property(self):
        with self.subTest("Objective-C"):
            o = OC_WithProperty.alloc().init()
            self.assertEqual(o.value, 9 + 4)
            self.assertEqual(o.value2, 9 * 2)

            o.__dict__["value"] = 40
            self.assertEqual(o.value, 9 + 4)
            self.assertEqual(o.value2, 9 * 2)

        with self.subTest("Python"):
            o = Py_WithProperty()
            self.assertEqual(o.value, 9 + 4)
            self.assertEqual(o.value2, 9 * 2)

            o.__dict__["value"] = 40
            self.assertEqual(o.value, 9 + 4)
            self.assertEqual(o.value2, 9 * 2)


class MemoryManagedThroughIMPs(TestCase):
    def test_retain_release(self):
        value = NSObject.alloc().init()

        imp_retain = NSObject.instanceMethodForSelector_(b"retain")
        imp_release = NSObject.instanceMethodForSelector_(b"release")

        self.assertEqual(value.retainCount(), 1)
        imp_retain(value)
        self.assertEqual(value.retainCount(), 2)
        imp_release(value)
        self.assertEqual(value.retainCount(), 1)

        del value

    def test_dealloc(self):
        imp_dealloc = NSObject.instanceMethodForSelector_(b"dealloc")

        class OC_SuperThroughIMP(NSObject):
            def dealloc(self):
                nonlocal cnt
                cnt += 1
                imp_dealloc(self)

        cnt = 0
        v = OC_SuperThroughIMP.alloc().init()
        del v
        self.assertEqual(cnt, 1)

    def test_del_resolving_fails(self):
        o = NSObject.alloc().init()
        with self.assertRaisesRegex(
            AttributeError, "'NSObject' object has no attribute '__del__'"
        ):
            o.__del__

    def test_class_resolving_fails(self):
        o = NSObject.alloc().init()
        with self.assertRaisesRegex(
            AttributeError, "'NSObject' object has no attribute 'alloc'"
        ):
            o.alloc

        o = Py_RefCountRaises.alloc().init()
        with self.assertRaisesRegex(
            AttributeError, "'Py_RefCountRaises' object has no attribute 'alloc'"
        ):
            o.alloc
        o.alloc = Py_RefCountRaises.alloc
        self.assertEqual(o.alloc, Py_RefCountRaises.alloc)


class TestVirtualSelector(TestCase):
    def test_virtual_selector(self):
        with self.assertRaisesRegex(AttributeError, "virtualmethod"):
            OC_CustomMethods.pyobjc_instanceMethods.virtualmethod

        o = OC_CustomMethods.alloc().init()
        self.assertEqual(o.virtualmethod(), 99)

        self.assertEqual(o.pyobjc_instanceMethods.virtualmethod(), 99)

        with self.assertRaisesRegex(AttributeError, "virtualmethod"):
            OC_CustomMethods.pyobjc_instanceMethods.virtualmethod

        with self.assertRaisesRegex(
            AttributeError,
            "'OC_CustomMethods' object has no attribute 'novirtualmethod'",
        ):
            o.novirtualmethod

    def test_virtual_class_selector(self):
        self.assertEqual(OC_CustomMethods.virtualclassmethod(), -3.14)
        self.assertEqual(
            OC_CustomMethods.pyobjc_classMethods.virtualclassmethod(), -3.14
        )

        with self.assertRaisesRegex(
            AttributeError, "No attribute novirtualclassmethod"
        ):
            OC_CustomMethods.novirtualclassmethod
