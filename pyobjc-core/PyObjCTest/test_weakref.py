import weakref

from PyObjCTest.fnd import NSArray, NSObject
from PyObjCTools.TestSupport import TestCase, min_os_level
import objc
from . import corefoundation

CFUUIDRef = objc.registerCFSignature(
    "CFUUIDRef",
    corefoundation.OC_TestCoreFoundation.signatureForCFUUIDRef(),
    corefoundation.OC_TestCoreFoundation.typeidForCFUUIDRef(),
)


class OC_WeakrefTest1(NSObject):
    pass


class OC_WeakrefTest2(OC_WeakrefTest1):
    pass


class TestWeakrefs(TestCase):
    def testPureObjC(self):
        o = NSObject.new()
        with self.assertRaisesRegex(
            TypeError, "cannot create weak reference to 'NSObject' object"
        ):
            weakref.ref(o)

    def testFirstGenPython(self):
        o = OC_WeakrefTest1.new()
        with self.assertRaisesRegex(
            TypeError, "cannot create weak reference to 'OC_WeakrefTest1' object"
        ):
            weakref.ref(o)

    def testSecondGenPython(self):
        o = OC_WeakrefTest2.new()
        with self.assertRaisesRegex(
            TypeError, "cannot create weak reference to 'OC_WeakrefTest2' object"
        ):
            weakref.ref(o)


class TestObjCWeakRef(TestCase):
    @min_os_level("10.7")
    def test_weakref_to_cftype(self):
        o = corefoundation.OC_TestCoreFoundation.createUUID()

        with self.assertRaisesRegex(
            TypeError,
            "Expecting a Cocoa object, got instance of CoreFoundation type '.*'",
        ):
            objc.WeakRef(o)

    @min_os_level("10.7")
    def test_weakref_to_python(self):
        with self.assertRaisesRegex(
            TypeError, "Expecting a Cocoa object, got instance of 'int'"
        ):
            objc.WeakRef(1)
        with self.assertRaisesRegex(
            TypeError, "Expecting a Cocoa object, got instance of 'str'"
        ):
            objc.WeakRef("hello")
        with self.assertRaisesRegex(
            TypeError, "Expecting a Cocoa object, got instance of 'bytes'"
        ):
            objc.WeakRef(b"hello")
        with self.assertRaisesRegex(
            TypeError, "Expecting a Cocoa object, got instance of 'list'"
        ):
            objc.WeakRef([])
        with self.assertRaisesRegex(
            TypeError, "Expecting a Cocoa object, got instance of 'TestObjCWeakRef'"
        ):
            objc.WeakRef(self)

    @min_os_level("10.7")
    def test_weakref_to_objc(self):
        with objc.autorelease_pool():

            o = NSObject.alloc().init()
            a = NSArray.arrayWithObject_(o)

            r = objc.WeakRef(o)
            self.assertIs(r(), o)

            del o

        with objc.autorelease_pool():
            self.assertIsInstance(r(), NSObject)
            del a

        self.assertIs(r(), None)

    @min_os_level("10.7")
    def test_weakref_call_interface(self):
        with objc.autorelease_pool():
            o = NSObject.alloc().init()
            a = NSArray.arrayWithObject_(o)

            r = objc.WeakRef(object=o)
            self.assertIs(r(), o)

            with self.assertRaisesRegex(TypeError, ".*expected no arguments, got 1"):
                r(1)

            with self.assertRaisesRegex(
                TypeError,
                "(.*does not accept keyword arguments)|(keyword arguments not supported)",
            ):
                r(x=1)

            with self.assertRaisesRegex(
                TypeError,
                r"(function missing required argument 'object' \(pos 1\))|(Required argument 'object' \(pos 1\) not found)",
            ):
                objc.WeakRef(value=o)

            with self.assertRaisesRegex(
                TypeError, r"function takes at most 1 argument \(2 given\)"
            ):
                objc.WeakRef(o, value=o)

            with self.assertRaisesRegex(
                TypeError, r"function takes at most 1 argument \(2 given\)"
            ):
                objc.WeakRef(o, o)

            del o
            del a
        del r

    @min_os_level("10.7")
    def test_no_subclassing(self):
        with self.assertRaisesRegex(TypeError, ".*not an acceptable base type"):

            class MyRef(objc.WeakRef):
                pass

    def test_weakrefs(self):
        t = objc.WeakRef["a"]
        self.assertIsGenericAlias(t, objc.WeakRef, ("a",))
