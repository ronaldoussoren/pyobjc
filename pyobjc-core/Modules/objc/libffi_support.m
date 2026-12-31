/*
 * Support for libffi (http://sources.redhat.com/libffi)
 *
 * libffi is a library that makes it possible to dynamically create calls
 * to C functions (without knowing the signature at compile-time). It also
 * provides a way to create closures, that is dynamically create functions with
 * a runtime specified interface.
 *
 * This file contains functions to dynamically call objc_msgSendSuper and to
 * dynamically create IMPs for use in Objective-C method dispatch tables. The
 * file 'register.m' contains compile-time generated equivalents of these.
 *
 * FIXME: There's way to much duplicated code in here, please refactor me.
 */
#include "pyobjc.h"

#import <CoreFoundation/CoreFoundation.h>
#import <Foundation/NSHost.h>

NS_ASSUME_NONNULL_BEGIN

static const char gCharEncoding[] = {_C_CHR, 0};

/*
 * Define SMALL_STRUCT_LIMIT as the largest struct that will be returned
 * in registers instead of with a hidden pointer argument.
 */
#if defined(__x86_64__)

#define SMALL_STRUCT_LIMIT 16

#elif defined(__arm64__)

/* pass */

#else

#error "Unsupported CPU architecture"

#endif

#ifndef FFI_CLOSURES
#error "Need FFI_CLOSURES!"
#endif

// LCOV_EXCL_START
const char*
PyObjC_ffi_status_str(ffi_status rv)
{
    switch (rv) {
    case FFI_OK:
        return "OK";
    case FFI_BAD_TYPEDEF:
        return "bad typedef";
    case FFI_BAD_ABI:
        return "bad ABI";
    default:
        return "UNKNOWN";
    }
}
// LCOV_EXCL_STOP

static PyObject* array_types  = NULL;
static PyObject* struct_types = NULL;

int
PyObjCFFI_Setup(PyObject* m __attribute__((__unused__)))
{
    array_types = PyDict_New();
    if (unlikely(array_types == NULL)) { // LCOV_BR_EXCL_LINE
        return -1;                       // LCOV_EXCL_LINE
    }
    struct_types = PyDict_New();
    if (unlikely(struct_types == NULL)) { // LCOV_BR_EXCL_LINE
        return -1;                        // LCOV_EXCL_LINE
    }
    return 0;
}

#ifdef PyObjC_DEBUG
/*
 * describe_ffitype and describe_cif are useful during debugging,
 * and are therefore made available when PyObjC_DEBUG is turned on
 * even though they aren't actually called anywhere.
 */

static void
describe_ffitype(ffi_type* type)
{
    switch (type->type) {
    case FFI_TYPE_VOID:
        printf("%s", "void");
        break;
    case FFI_TYPE_INT:
        printf("%s", "int");
        break;
    case FFI_TYPE_FLOAT:
        printf("%s", "float");
        break;
    case FFI_TYPE_DOUBLE:
        printf("%s", "double");
        break;
#if FFI_TYPE_LONGDOUBLE != FFI_TYPE_DOUBLE
    case FFI_TYPE_LONGDOUBLE:
        printf("%s", "long double");
        break;
#endif
    case FFI_TYPE_UINT8:
        printf("%s", "uint8");
        break;
    case FFI_TYPE_SINT8:
        printf("%s", "sint8");
        break;
    case FFI_TYPE_UINT16:
        printf("%s", "uint16");
        break;
    case FFI_TYPE_SINT16:
        printf("%s", "sint16");
        break;
    case FFI_TYPE_UINT32:
        printf("%s", "uint32");
        break;
    case FFI_TYPE_SINT32:
        printf("%s", "sint32");
        break;
    case FFI_TYPE_UINT64:
        printf("%s", "uint64");
        break;
    case FFI_TYPE_SINT64:
        printf("%s", "sint64");
        break;
    case FFI_TYPE_POINTER:
        printf("%s", "*");
        break;
    case FFI_TYPE_STRUCT: {
        ffi_type** elems = type->elements;

        printf("%s", "struct { ");
        if (elems) {
            while (*elems) {
                describe_ffitype(*(elems++));
                printf("%s", "; ");
            }
        }
        printf("%s", "}");
    } break;

    default:
        /* Don't abort, this is called from the debugger */
        printf("?(%d)", type->type);
    }
}

static void describe_cif(ffi_cif* cif) __attribute__((__unused__));

static void
describe_cif(ffi_cif* cif)
{
    size_t i;

    printf("<ffi_cif abi=%d nargs=%d  bytes=%d flags=%#x args=[", cif->abi, cif->nargs,
           cif->bytes, cif->flags);
    for (i = 0; i < cif->nargs; i++) {
        describe_ffitype(cif->arg_types[i]);
        printf("%s", ", ");
    }
    printf("%s", "] rettype=");
    describe_ffitype(cif->rtype);
    printf("%s", ">\n");
}

#endif /* PyObjC_DEBUG */

static Py_ssize_t
num_struct_fields(const char* orig_argtype)
{
    const char* _Nullable argtype = orig_argtype;
    Py_ssize_t res                = 0;

    assert(*argtype == _C_STRUCT_B);
    while (*argtype != _C_STRUCT_E && *argtype != '=')
        argtype++;
    if (*argtype == _C_STRUCT_E) {
        return 0; // LCOV_EXCL_LINE
    }

    argtype++;
    while (*argtype != _C_STRUCT_E) {
        if (unlikely(*argtype == '"')) { // LCOV_BR_EXCL_LINE
            // LCOV_EXCL_START
            /* Skip field name */
            argtype++;
            while (*argtype != '\0' && *argtype++ != '"') {
            }
            // LCOV_EXCL_STOP
        } // LCOV_EXCL_LINE

        argtype = PyObjCRT_SkipTypeSpec(argtype);
        if (unlikely(argtype == NULL)) { // LCOV_BR_EXCL_LINE
            return -1;                   // LCOV_EXCL_LINE
        }
        res++;
    }
    return res;
}

/* Capsule cleanup helper functions.
 *
 * These functions will never actually be
 * called because the capsules are stored in
 * dictionaries that will never overwrite an
 * existing key, or be cleared.
 */
// LCOV_EXCL_START
static void
free_type(void* obj)
{
    PyMem_Free(((ffi_type*)obj)->elements);
    PyMem_Free(obj);
}

static void
cleanup_ffitype_capsule(PyObject* ptr)
{
    free_type(PyCapsule_GetPointer(ptr, "objc.__ffi_type__"));
}
// LCOV_EXCL_STOP

static ffi_type* _Nullable array_to_ffi_type(const char* argtype)
{

    PyObject*  v;
    ffi_type*  type;
    Py_ssize_t field_count;
    Py_ssize_t i;
    int        r;

    assert(array_types != NULL);

    PyObject* typestr = PyUnicode_FromString(argtype);
    if (unlikely(typestr == NULL)) { // LCOV_BR_EXCL_LINE
        return NULL;                 // LCOV_EXCL_LINE
    }
    switch (PyDict_GetItemRef(array_types, typestr, &v)) { // LCOV_BR_EXCL_LINE
    case -1:
        Py_DECREF(typestr); // LCOV_EXCL_LINE
        return NULL;        // LCOV_EXCL_LINE
    case 1:
        Py_DECREF(typestr);
        ffi_type* result = (ffi_type*)PyCapsule_GetPointer(v, "objc.__ffi_type__");
        Py_DECREF(v);
        return result;
    }

    /* We don't have a type description yet, dynamically
     * create it.
     */
    field_count = atoi(argtype + 1);

    type = PyMem_Malloc(sizeof(*type));
    if (unlikely(type == NULL)) { // LCOV_BR_EXCL_LINE
        // LCOV_EXCL_START
        Py_DECREF(typestr);
        PyErr_NoMemory();
        return NULL;
        // LCOV_EXCL_STOP
    }
    type->size      = PyObjCRT_SizeOfType(argtype);
    type->alignment = PyObjCRT_AlignOfType(argtype);

    /* Libffi doesn't really know about arrays as part of larger
     * data-structures (e.g. struct foo { int field[3]; };). We fake it
     * by treating the nested array as a struct. These seems to work
     * fine on MacOS X.
     */
    type->type     = FFI_TYPE_STRUCT;
    type->elements = PyMem_Malloc((1 + field_count) * sizeof(ffi_type*));
    if (unlikely(type->elements == NULL)) { // LCOV_BR_EXCL_LINE
        // LCOV_EXCL_START
        Py_DECREF(typestr);
        PyMem_Free(type);
        PyErr_NoMemory();
        return NULL;
        // LCOV_EXCL_STOP
    }

    while (isdigit(*++argtype))
        ;
    type->elements[0] = PyObjCFFI_Typestr2FFI(argtype);
    if (unlikely(type->elements[0] == NULL)) { // LCOV_BR_EXCL_LINE
        /* Unsupported element type */
        // LCOV_EXCL_START
        Py_DECREF(typestr);
        PyMem_Free(type);
        return NULL;
        // LCOV_EXCL_STOP
    }

    for (i = 1; i < field_count; i++) {
        type->elements[i] = type->elements[0];
    }
    type->elements[field_count] = 0;

    v = PyCapsule_New(type, "objc.__ffi_type__", cleanup_ffitype_capsule);
    if (unlikely(v == NULL)) { // LCOV_BR_EXCL_LINE
        // LCOV_EXCL_START
        Py_DECREF(typestr);
        free_type(type);
        return NULL;
        // LCOV_EXCL_STOP
    }

    assert(!PyErr_Occurred());

    /*
     * Use ``array_types.setdefault`` to ensure we don't
     * replace an existing registration in a race condition
     * (which could result in use-after-free)
     */
    PyObject* actual = NULL;
    r                = PyDict_SetDefaultRef(array_types, typestr, v, &actual);
    if (unlikely(r == -1)) { // LCOV_BR_EXCL_LINE
        // LCOV_EXCL_START
        Py_DECREF(v);
        Py_DECREF(typestr);
        return NULL;
        // LCOV_EXCL_STOP
    }

    type = (ffi_type*)PyCapsule_GetPointer(actual, "objc.__ffi_type__");
    Py_CLEAR(actual);
    if (unlikely(type == NULL)) { // LCOV_BR_EXCL_LINE
        // LCOV_EXCL_START
        Py_DECREF(v);
        Py_DECREF(typestr);
        return NULL;
        // LCOV_EXCL_STOP
    }

    Py_DECREF(v);
    Py_DECREF(typestr);

    return type;
}

static ffi_type* _Nullable struct_to_ffi_type(const char* argtype)
{
    PyObject*   v;
    ffi_type*   type;
    Py_ssize_t  field_count;
    const char* curtype;
    int         r;

    PyObject* typestr = PyUnicode_FromString(argtype);
    if (unlikely(typestr == NULL)) { // LCOV_BR_EXCL_LINE
        return NULL;                 // LCOV_EXCL_LINE
    }
    switch (PyDict_GetItemRef(struct_types, typestr, &v)) { // LCOV_BR_EXCL_LINE
    case -1:
        // LCOV_EXCL_START
        Py_DECREF(typestr);
        return NULL;
        // LCOV_EXCL_STOP
    case 1:
        Py_DECREF(typestr);
        ffi_type* result = (ffi_type*)PyCapsule_GetPointer(v, "objc.__ffi_type__");
        Py_DECREF(v);
        return result;
    }

    /* We don't have a type description yet, dynamically
     * create it.
     */
    field_count = num_struct_fields(argtype);
    if (unlikely(field_count == -1)) { // LCOV_BR_EXCL_LINE
        /* NOTE: this cannot happen, the code calling this function has
         * already checked the validity of 'argtype'
         */
        // LCOV_EXCL_START
        Py_DECREF(typestr);
        PyErr_Format(PyObjCExc_InternalError, "Cannot determine layout of %s", argtype);
        return NULL;
        // LCOV_EXCL_STOP
    }

    type = PyMem_Malloc(sizeof(*type));
    if (unlikely(type == NULL)) { // LCOV_BR_EXCL_LINE
        // LCOV_EXCL_START
        Py_DECREF(typestr);
        PyErr_NoMemory();
        return NULL;
        // LCOV_EXCL_STOP
    }

    type->size      = PyObjCRT_SizeOfType(argtype);
    type->alignment = PyObjCRT_AlignOfType(argtype);
    type->type      = FFI_TYPE_STRUCT;
    type->elements  = PyMem_Malloc((1 + field_count) * sizeof(ffi_type*));

    if (unlikely(type->elements == NULL)) { // LCOV_BR_EXCL_LINE
        // LCOV_EXCL_START
        Py_DECREF(typestr);
        PyMem_Free(type);
        PyErr_NoMemory();
        return NULL;
        // LCOV_EXCL_STOP
    }

    field_count = 0;
    curtype     = argtype + 1;
    while (*curtype != _C_STRUCT_E && *curtype != '=')
        curtype++;

    if (*curtype == '=') {
        curtype++;

        while (*curtype != _C_STRUCT_E) {
            if (unlikely(*curtype == '"')) { // LCOV_BR_EXCL_LINE
                // LCOV_EXCL_START
                /* Skip field name */
                curtype++;
                while (*curtype != '\0' && *curtype++ != '"') {
                }
                // LCOV_EXCL_STOP
            } // LCOV_EXCL_LINE

            type->elements[field_count] = PyObjCFFI_Typestr2FFI(curtype);

            if (unlikely(type->elements[field_count] == NULL)) { // LCOV_BR_EXCL_LINE
                /* NOTE: Can only happen when running out of memory, or
                 * when the type string is invalid. The type string has
                 * already been checked by our caller.
                 */
                // LCOV_EXCL_START
                free_type(type);
                Py_DECREF(typestr);
                return NULL;
                // LCOV_EXCL_STOP
            }

            field_count++;
            curtype = PyObjCRT_SkipTypeSpec(curtype);

            if (unlikely(curtype == NULL)) { // LCOV_BR_EXCL_LINE
                // LCOV_EXCL_START
                Py_DECREF(typestr);
                free_type(type);
                return NULL;
                // LCOV_EXCL_STOP
            }
        }
    }

    type->elements[field_count] = NULL;

    v = PyCapsule_New(type, "objc.__ffi_type__", cleanup_ffitype_capsule);
    if (unlikely(v == NULL)) { // LCOV_BR_EXCL_LINE
        // LCOV_EXCL_START
        Py_DECREF(typestr);
        free_type(type);
        return NULL;
        // LCOV_EXCL_STOP
    }

    PyObject* actual = NULL;
    r                = PyDict_SetDefaultRef(struct_types, typestr, v, &actual);
    Py_CLEAR(v);
    Py_CLEAR(typestr);
    if (unlikely(r == -1)) { // LCOV_BR_EXCL_LINE
        // LCOV_EXCL_START
        return NULL;
        // LCOV_EXCL_STOP
    }

    type = (ffi_type*)PyCapsule_GetPointer(actual, "objc.__ffi_type__");
    Py_CLEAR(actual);
    if (unlikely(type == NULL)) { // LCOV_BR_EXCL_LINE
        // LCOV_EXCL_START
        return NULL;
        // LCOV_EXCL_STOP
    }

    return type;
}

ffi_type* _Nullable PyObjCFFI_Typestr2FFI(const char* argtype)
{
    const char* _Nullable t = PyObjCRT_SkipTypeQualifiers(argtype);
    if (unlikely(t == NULL)) // LCOV_BR_EXCL_LINE
        return NULL;         // LCOV_EXCL_LINE
    argtype = t;
    switch (*argtype) { // LCOV_BR_EXCL_LINE
    case _C_VOID:
        return &ffi_type_void;
    case _C_ID:
        return &ffi_type_pointer;
    case _C_CLASS:
        return &ffi_type_pointer;
    case _C_SEL:
        return &ffi_type_pointer;
    case _C_CHR:
        return &ffi_type_schar;
    case _C_CHAR_AS_INT:
        return &ffi_type_schar;
    case _C_CHAR_AS_TEXT:
        return &ffi_type_schar;
    case _C_BOOL:
        return &ffi_type_schar;
    case _C_NSBOOL:
        return &ffi_type_schar;
    case _C_UCHR:
        return &ffi_type_uchar;
    case _C_SHT:
        return &ffi_type_sshort;
    case _C_UNICHAR:
        return &ffi_type_ushort;
    case _C_USHT:
        return &ffi_type_ushort;
    case _C_INT:
        return &ffi_type_sint;
    case _C_UINT:
        return &ffi_type_uint;
    case _C_LNG:
        return &ffi_type_sint64; /* ffi_type_slong */
    case _C_ULNG:
        return &ffi_type_uint64; /* ffi_type_ulong */
    case _C_LNG_LNG:
        return &ffi_type_sint64;
    case _C_ULNG_LNG:
        return &ffi_type_uint64;
    case _C_FLT:
        return &ffi_type_float;
    case _C_DBL:
        return &ffi_type_double;
    case _C_LNG_DBL:
        return &ffi_type_longdouble;
    case _C_CHARPTR:
        return &ffi_type_pointer;
    case _C_PTR:
        return &ffi_type_pointer;

    case _C_ARY_B:
        return array_to_ffi_type(argtype);

    case _C_VECTOR_B:
        PyErr_SetString(PyExc_NotImplementedError,
                        "Vector types not supported by libffi caller");
        return NULL;

    case _C_STRUCT_B:
        return struct_to_ffi_type(argtype);

    default:
        /* Cannot happen, see earlier explanation */
        // LCOV_EXCL_START
        PyErr_Format(PyExc_NotImplementedError, "Type '0x%x' (%c) not supported",
                     *argtype, *argtype);
        return NULL;
        // LCOV_EXCL_STOP
    }
}

static Py_ssize_t
extract_count(int arrayarg, const char* type, void* pvalue)
{
    Py_ssize_t result;
    type = PyObjCRT_SkipTypeQualifiers(type);
    switch (*type) {
    case _C_ID: {
        /* Extract the length of a container, that's the
         * only kind of API where using 'extract_count'
         * is used with Apple's frameworks.
         */
        NSArray* value = *(id*)pvalue;
        if (!value) {
            result = 0;
            goto done;
        } else if ([value respondsToSelector:@selector(count)]) {
            result = [value count];
            goto done;
        } else {
            /* Fall through to error case */
        }
    } break;

    case _C_CHR:
        result = (Py_ssize_t) * (char*)pvalue;
        goto done;
    case _C_CHAR_AS_INT:
        result = (Py_ssize_t) * (char*)pvalue;
        goto done;
    case _C_UCHR:
        result = (Py_ssize_t) * (unsigned char*)pvalue;
        goto done;
    case _C_SHT:
        result = (Py_ssize_t) * (short*)pvalue;
        goto done;
    case _C_USHT:
        result = (Py_ssize_t) * (unsigned short*)pvalue;
        goto done;
    case _C_INT:
        result = (Py_ssize_t) * (int*)pvalue;
        goto done;
    case _C_UINT:
        result = (Py_ssize_t) * (unsigned int*)pvalue;
        goto done;
    case _C_LNG:
        result = (Py_ssize_t) * (long*)pvalue;
        goto done;
    case _C_ULNG:
        result = (Py_ssize_t) * (unsigned long*)pvalue;
        goto done;
    case _C_LNG_LNG:
        result = (Py_ssize_t) * (long long*)pvalue;
        goto done;
    case _C_ULNG_LNG:
        result = (Py_ssize_t) * (unsigned long long*)pvalue;
        goto done;
    case _C_CHARPTR:
        result = (Py_ssize_t) * *(char**)pvalue;
        goto done;

    case _C_PTR:
        switch (type[1]) {
        case _C_ID: {
            if ((!*(id**)pvalue)) {
                result = 0;
                goto done;
            }
            NSArray* value = **(id**)pvalue;
            if (!value) {
                result = 0;
                goto done;
            } else if ([value respondsToSelector:@selector(count)]) {
                result = [value count];
                goto done;
            } else {
                /* Fall through to error case */
            }
        } break;
        case _C_CHR:
            result = (Py_ssize_t) * *(char**)pvalue;
            goto done;
        case _C_CHAR_AS_INT:
            result = (Py_ssize_t) * *(char**)pvalue;
            goto done;
        case _C_UCHR:
            result = (Py_ssize_t) * *(unsigned char**)pvalue;
            goto done;
        case _C_SHT:
            result = (Py_ssize_t) * *(short**)pvalue;
            goto done;
        case _C_USHT:
            result = (Py_ssize_t) * *(unsigned short**)pvalue;
            goto done;
        case _C_INT:
            result = (Py_ssize_t) * *(int**)pvalue;
            goto done;
        case _C_UINT:
            result = (Py_ssize_t) * *(unsigned int**)pvalue;
            goto done;
        case _C_LNG:
            result = (Py_ssize_t) * *(long**)pvalue;
            goto done;
        case _C_ULNG:
            result = (Py_ssize_t) * *(unsigned long**)pvalue;
            goto done;
        case _C_LNG_LNG:
            result = (Py_ssize_t) * *(long long**)pvalue;
            goto done;
        case _C_ULNG_LNG:
            result = (Py_ssize_t) * *(unsigned long long**)pvalue;
            goto done;
        }

        if (strncmp(type + 1, @encode(NSRange), sizeof(@encode(NSRange)) - 1) == 0) {
            result = (Py_ssize_t)((*(NSRange**)pvalue)->length);
            goto done;
        }

        if (strncmp(type + 1, @encode(CFRange), sizeof(@encode(CFRange)) - 1) == 0) {
            result = (Py_ssize_t)((*(CFRange**)pvalue)->length);
            goto done;
        }

        if (unlikely(strncmp(type + 1, "{_CFRange=qq}", sizeof("{_CFRange=qq}") - 1)
                     == 0)) {
            result = (Py_ssize_t)((*(CFRange**)pvalue)->length);
            goto done;
        }

        if (unlikely(strncmp(type + 1, "{_CFRange=ll}", sizeof("{_CFRange=ll}") - 1)
                     == 0)) {
            result = (Py_ssize_t)((*(CFRange**)pvalue)->length);
            goto done;
        }
        if (unlikely(strncmp(type + 1, "{CFRange=qq}", sizeof("{CFRange=qq}") - 1)
                     == 0)) {
            result = (Py_ssize_t)((*(CFRange**)pvalue)->length);
            goto done;
        }

        if (unlikely(strncmp(type + 1, "{CFRange=ll}", sizeof("{CFRange=ll}") - 1)
                     == 0)) {
            result = (Py_ssize_t)((*(CFRange**)pvalue)->length);
            goto done;
        }

        /* Fall through: */
    }

    if (strncmp(type, @encode(NSRange), sizeof(@encode(NSRange)) - 1) == 0) {
        result = (Py_ssize_t)(((NSRange*)pvalue)->length);
        goto done;
    }

    if (strncmp(type, @encode(CFRange), sizeof(@encode(CFRange)) - 1) == 0) {
        result = (Py_ssize_t)(((CFRange*)pvalue)->length);
        goto done;
    }

    if (unlikely(strncmp(type, "{_CFRange=qq}", sizeof("{_CFRange=qq}") - 1) == 0)) {
        result = (Py_ssize_t)(((CFRange*)pvalue)->length);
        goto done;
    }

    if (unlikely(strncmp(type, "{_CFRange=ll}", sizeof("{_CFRange=ll}") - 1) == 0)) {
        result = (Py_ssize_t)(((CFRange*)pvalue)->length);
        goto done;
    }

    if (unlikely(strncmp(type, "{CFRange=qq}", sizeof("{CFRange=qq}") - 1) == 0)) {
        result = (Py_ssize_t)(((CFRange*)pvalue)->length);
        goto done;
    }

    if (unlikely(strncmp(type, "{CFRange=ll}", sizeof("{CFRange=ll}") - 1) == 0)) {
        result = (Py_ssize_t)(((CFRange*)pvalue)->length);
        goto done;
    }

    if (strncmp(type, @encode(CFArrayRef), sizeof(@encode(CFArrayRef)) - 1) == 0
        || strncmp(type, @encode(CFMutableArrayRef),
                   sizeof(@encode(CFMutableArrayRef)) - 1)
               == 0) {

        result = (Py_ssize_t)CFArrayGetCount(*(CFArrayRef*)pvalue);
        goto done;
    }
    if (strncmp(type, @encode(CFArrayRef*), sizeof(@encode(CFArrayRef*)) - 1) == 0
        || strncmp(type, @encode(CFMutableArrayRef*),
                   sizeof(@encode(CFMutableArrayRef*)) - 1)
               == 0) {

        result = (Py_ssize_t)CFArrayGetCount(**(CFArrayRef**)pvalue);
        goto done;
    }

    if (arrayarg == -1) {
        PyErr_Format(PyExc_TypeError,
                     "Don't know how to extract count from result with encoding: %s",
                     type);
    } else {
        PyErr_Format(
            PyExc_TypeError,
            "Don't know how to extract count from argument %ld with encoding: %s",
            arrayarg, type);
    }
    return -1;

done:
    if (result < 0) {
        if (arrayarg == -1) {
            /* Negative values are treated as 0, this allows using
             * "c_array_length_in_result" annotations for read(2) and
             * similar APIs.
             */
            return 0;
        } else {
            PyErr_Format(PyExc_ValueError, "negative count in argument %d: %ld", arrayarg,
                         result);
        }
        return -1;
    }
    return result;
}

/* Support for printf format strings */
static Py_ssize_t
parse_printf_args(PyObject* py_format, PyObject* const* args, size_t nargs,
                  Py_ssize_t argoffset, void** byref, struct byref_attr* byref_attr,
                  ffi_type** arglist, void** values, Py_ssize_t curarg,
                  Py_ssize_t* argCount)
{
    /* Walk the format string as a UTF-8 encoded ASCII value. This isn't
     * perfect but keeps the code simple.
     */
    Py_ssize_t maxarg = nargs;

    PyObject*   encoded;
    const char* format;
    PyObject*   v;

    assert(byref != NULL && byref_attr != NULL);

    if (PyBytes_Check(py_format)) {
        encoded = py_format;
        Py_INCREF(encoded);
        format = PyBytes_AsString(encoded);

    } else if (PyUnicode_Check(py_format)) {
        format = PyUnicode_AsUTF8(py_format);
        if (unlikely(format != NULL)) { // LCOV_BR_EXCL_LINE
            encoded = py_format;
            Py_INCREF(encoded);

        } else {
            return -1; // LCOV_EXCL_LINE
        }

    } else {
        PyErr_Format(PyExc_TypeError, "Unsupported format string type, %s",
                     Py_TYPE(py_format)->tp_name);
        return -1;
    }

    /* The first two cases above set 'format',
     * the third case bails out with an error.
     */
    assert(format != NULL);

    format = strchr(format, '%');
    while (format && *format != '\0') {
        char typecode;

        /* Skip '%' */
        format++;

        /* Check for '%%' escape */
        if (*format == '%') {
            format++;
            format = strchr(format, '%');
            continue;
        }

        /* Skip flags */
        while (1) {
            if (!*format)
                break;
            if ((*format == '#') || (*format == '0') || (*format == '-')
                || (*format == ' ') || (*format == '+') || (*format == '\'')) {

                format++;
            } else {
                break;
            }
        }

        /* Field width */
        if (*format == '*') {
            if (argoffset >= maxarg) {
                PyErr_Format(PyExc_ValueError,
                             "Too few arguments for format string [cur:%ld/len:%ld]",
                             argoffset, maxarg);
                Py_DECREF(encoded);
                return -1;
            }
            format++;
            byref[curarg] = PyMem_Malloc(sizeof(int));
            if (unlikely(byref[curarg] == NULL)) { // LCOV_BR_EXCL_LINE
                // LCOV_EXCL_START
                Py_DECREF(encoded);
                return -1;
                // LCOV_EXCL_STOP
            }

            if (depythonify_c_value(@encode(int), args[argoffset], byref[curarg]) < 0) {
                PyMem_Free(byref[curarg]);
                byref[curarg] = NULL;
                Py_DECREF(encoded);
                return -1;
            }
            values[curarg]           = byref[curarg];
            arglist[curarg]          = PyObjCFFI_Typestr2FFI(@encode(int));
            byref_attr[curarg].token = 0;
            *argCount                = MAX(*argCount, curarg);

            argoffset++;
            curarg++;

        } else {
            while (isdigit(*format))
                format++;
        }

        /* Precision */
        if (*format == '.') {
            format++;
            if (*format == '*') {
                format++;
                if (argoffset >= maxarg) {
                    PyErr_Format(PyExc_ValueError,
                                 "Too few arguments for format string [cur:%ld/len:%ld]",
                                 argoffset, maxarg);
                    Py_DECREF(encoded);
                    return -1;
                }
                byref[curarg] = PyMem_Malloc(sizeof(long long));
                if (unlikely(byref[curarg] == NULL)) { // LCOV_BR_EXCL_LINE
                    // LCOV_EXCL_START
                    Py_DECREF(encoded);
                    return -1;
                    // LCOV_EXCL_STOP
                }

                if (depythonify_c_value(@encode(int), args[argoffset], byref[curarg])
                    < 0) {
                    PyMem_Free(byref[curarg]);
                    byref[curarg] = NULL;
                    Py_DECREF(encoded);
                    return -1;
                }
                values[curarg]           = byref[curarg];
                arglist[curarg]          = PyObjCFFI_Typestr2FFI(@encode(int));
                byref_attr[curarg].token = 0;
                *argCount                = MAX(*argCount, curarg);
                argoffset++;
                curarg++;
            } else {
                while (isdigit(*format))
                    format++;
            }
        }

        /* length modifier */
        typecode = 0;

        if (*format == 'h') {
            format++;

            if (*format == 'h') {
                format++;
            }

        } else if (*format == 'l') {
            format++;
            typecode = _C_LNG;
            if (*format == 'l') {
                typecode = _C_LNG_LNG;
                format++;
            }

        } else if (*format == 'q') {
            format++;
            typecode = _C_LNG_LNG;

        } else if (*format == 'j') {
            typecode = _C_LNG_LNG;
            format++;

        } else if (*format == 'z') {
            typecode = *@encode(size_t);
            format++;

        } else if (*format == 't') {
            typecode = *@encode(ptrdiff_t);
            format++;

        } else if (*format == 'L') {
            typecode = _C_LNG_DBL;
            format++;
        }

        if (argoffset >= maxarg) {
            PyErr_Format(PyExc_ValueError,
                         "Too few arguments for format string [cur:%ld/len:%ld]",
                         argoffset, maxarg);
            Py_DECREF(encoded);
            return -1;
        }

        /* And finally the info we're after: the actual format character */
        switch (*format) {
        case 'c':
        case 'C': {
            STATIC_ASSERT(sizeof(wchar_t) == 4, "size of wchar_t must be 4");

            byref[curarg] = PyMem_Malloc(sizeof(int));
            if (unlikely(byref[curarg] == NULL)) { // LCOV_BR_EXCL_LINE
                // LCOV_EXCL_START
                PyErr_NoMemory();
                Py_DECREF(encoded);
                return -1;
                // LCOV_EXCL_STOP
            }
            arglist[curarg] = PyObjCFFI_Typestr2FFI(@encode(int));
            v               = args[argoffset];
            if (PyUnicode_Check(v)) {

                if (PyUnicode_GetLength(v) != 1) {
                    PyErr_SetString(PyExc_ValueError, "Expecting string of length 1");
                    PyMem_Free(byref[curarg]);
                    byref[curarg] = NULL;
                    Py_DECREF(encoded);
                    return -1;
                }
                *(int*)byref[curarg] = PyUnicode_ReadChar(v, 0);

            } else if (depythonify_c_value(@encode(int), v, byref[curarg]) < 0) {
                PyMem_Free(byref[curarg]);
                byref[curarg] = NULL;
                Py_DECREF(encoded);
                return -1;
            }

            values[curarg]           = byref[curarg];
            byref_attr[curarg].token = 0;
            *argCount                = MAX(*argCount, curarg);

            argoffset++;
            curarg++;
        } break;

        case 'd':
        case 'i':
        case 'D':
            /* INT */
            if (*format == 'D') {
                typecode = _C_LNG;
            }

            if (typecode == _C_LNG_LNG || typecode == _C_ULNG_LNG) {
                byref[curarg] = PyMem_Malloc(sizeof(long long));

            } else if (typecode == _C_LNG || typecode == _C_ULNG) {
                byref[curarg] = PyMem_Malloc(sizeof(long));

            } else {
                typecode      = _C_INT;
                byref[curarg] = PyMem_Malloc(sizeof(int));
            }
            if (unlikely(byref[curarg] == NULL)) { // LCOV_BR_EXCL_LINE
                // LCOV_EXCL_START
                PyErr_NoMemory();
                return -1;
                // LCOV_EXCL_STOP
            }
            if (depythonify_c_value(&typecode, args[argoffset], byref[curarg]) < 0) {
                PyMem_Free(byref[curarg]);
                byref[curarg] = NULL;
                Py_DECREF(encoded);
                return -1;
            }
            values[curarg]           = byref[curarg];
            arglist[curarg]          = PyObjCFFI_Typestr2FFI(&typecode);
            byref_attr[curarg].token = 0;
            *argCount                = MAX(*argCount, curarg);

            argoffset++;
            curarg++;
            break;

        case 'o':
        case 'u':
        case 'x':
        case 'X':
        case 'U':
        case 'O':
            /* UNSIGNED */
            if (*format == 'U' || *format == 'X' || *format == 'O') {
                typecode = _C_LNG;
            }

            switch (typecode) {
            case _C_LNG:
            case _C_ULNG:
            case _C_LNG_LNG:
            case _C_ULNG_LNG: {
                _Static_assert(sizeof(long) == sizeof(long long),
                               "long and long long should have same size");
                byref[curarg] = PyMem_Malloc(sizeof(long));
                typecode      = _C_ULNG;
            }

            default:
                byref[curarg] = PyMem_Malloc(sizeof(int));
                typecode      = _C_UINT;
            }
            if (unlikely(byref[curarg] == NULL)) { // LCOV_BR_EXCL_LINE
                // LCOV_EXCL_START
                PyErr_NoMemory();
                Py_DECREF(encoded);
                return -1;
                // LCOV_EXCL_STOP
            }
            if (depythonify_c_value(&typecode, args[argoffset], byref[curarg]) < 0) {
                PyMem_Free(byref[curarg]);
                byref[curarg] = NULL;
                Py_DECREF(encoded);
                return -1;
            }
            values[curarg]           = byref[curarg];
            arglist[curarg]          = PyObjCFFI_Typestr2FFI(&typecode);
            byref_attr[curarg].token = 0;
            *argCount                = MAX(*argCount, curarg);

            argoffset++;
            curarg++;
            break;

        case 'f':
        case 'F':
        case 'e':
        case 'E':
        case 'g':
        case 'G':
        case 'a':
        case 'A':
            /* double */
            if (typecode != _C_LNG_DBL) {
                typecode      = _C_DBL;
                byref[curarg] = PyMem_Malloc(sizeof(double));
            } else {
                byref[curarg] = PyMem_Malloc(sizeof(long double));
            }
            if (unlikely(byref[curarg] == NULL)) { // LCOV_BR_EXCL_LINE
                // LCOV_EXCL_START
                PyErr_NoMemory();
                Py_DECREF(encoded);
                return -1;
                // LCOV_EXCL_STOP
            }

            if (depythonify_c_value(&typecode, args[argoffset], byref[curarg]) < 0) {
                PyMem_Free(byref[curarg]);
                byref[curarg] = NULL;
                Py_DECREF(encoded);
                return -1;
            }
            byref_attr[curarg].token = 0;
            values[curarg]           = byref[curarg];
            arglist[curarg]          = PyObjCFFI_Typestr2FFI(&typecode);
            *argCount                = MAX(*argCount, curarg);

            argoffset++;
            curarg++;
            break;

        case 's':
        case 'S':
            /* string */
            if (*format == 'S' || typecode == _C_LNG) {
                /* whar_t */
                v = byref_attr[curarg].obj = PyUnicode_FromObject(args[argoffset]);
                if (byref_attr[curarg].obj == NULL) {
                    Py_DECREF(encoded);
                    return -1;
                }

                byref[curarg] = PyUnicode_AsWideCharString(v, NULL);
                if (unlikely(byref[curarg] == NULL)) { // LCOV_BR_EXCL_LINE
                    // LCOV_EXCL_START
                    Py_DECREF(encoded);
                    return -1;
                    // LCOV_EXCL_STOP
                }
                byref_attr[curarg].token = 0;
                arglist[curarg]          = PyObjCFFI_Typestr2FFI(@encode(wchar_t*));
                values[curarg]           = byref + curarg;
                *argCount                = MAX(*argCount, curarg);

            } else {
                /* char */
                typecode      = _C_CHARPTR;
                byref[curarg] = PyMem_Malloc(sizeof(char*));
                if (unlikely(byref[curarg] == NULL)) { // LCOV_BR_EXCL_LINE
                    // LCOV_EXCL_START
                    PyErr_NoMemory();
                    Py_DECREF(encoded);
                    return -1;
                    // LCOV_EXCL_STOP
                }
                if (depythonify_c_value(&typecode, args[argoffset], byref[curarg]) < 0) {
                    PyMem_Free(byref[curarg]);
                    byref[curarg] = NULL;
                    Py_DECREF(encoded);
                    return -1;
                }
                byref_attr[curarg].token = 0;
                arglist[curarg]          = PyObjCFFI_Typestr2FFI(&typecode);
                values[curarg]           = byref[curarg];
                *argCount                = MAX(*argCount, curarg);
            }

            argoffset++;
            curarg++;
            break;

        case '@':
        case 'K':
            /* format %K is only used by NSPredicate */
            typecode      = _C_ID;
            byref[curarg] = PyMem_Malloc(sizeof(char*));
            if (unlikely(byref[curarg] == NULL)) { // LCOV_BR_EXCL_LINE
                // LCOV_EXCL_START
                PyErr_NoMemory();
                Py_DECREF(encoded);
                return -1;
                // LCOV_EXCL_STOP
            }
            if (depythonify_c_value(&typecode, args[argoffset], byref[curarg]) < 0) {
                PyMem_Free(byref[curarg]);
                byref[curarg] = NULL;
                Py_DECREF(encoded);
                return -1;
            }
            byref_attr[curarg].token = 0;
            values[curarg]           = byref[curarg];
            arglist[curarg]          = PyObjCFFI_Typestr2FFI(&typecode);
            *argCount                = MAX(*argCount, curarg);

            argoffset++;
            curarg++;
            break;

        case 'p':
            /* pointer */
            byref[curarg] = PyMem_Malloc(sizeof(char*));
            if (unlikely(byref[curarg] == NULL)) { // LCOV_BR_EXCL_LINE
                // LCOV_EXCL_START
                byref[curarg] = NULL;
                PyErr_NoMemory();
                Py_DECREF(encoded);
                return -1;
                // LCOV_EXCL_STOP
            }
            *((char**)byref[curarg]) = (char*)(args[argoffset]);
            byref_attr[curarg].token = 0;
            values[curarg]           = byref[curarg];
            arglist[curarg]          = PyObjCFFI_Typestr2FFI(@encode(void*));
            *argCount                = MAX(*argCount, curarg);

            argoffset++;
            curarg++;
            break;

        default:
            PyErr_SetString(PyExc_ValueError, "Invalid format string");
            Py_DECREF(encoded);
            return -1;
        }

        format = strchr(format + 1, '%');
    }

    Py_DECREF(encoded);

    if (argoffset != maxarg) {
        PyErr_Format(PyExc_ValueError, "Too many arguments for format string [%ld/%ld]",
                     argoffset, maxarg);
        return -1;
    }
    return curarg;
}

static Py_ssize_t
parse_varargs_array(PyObjCMethodSignature* methinfo, PyObject* const* args, size_t nargs,
                    Py_ssize_t argoffset, void** byref, ffi_type** arglist, void** values,
                    Py_ssize_t count, Py_ssize_t* argCount)
{
    Py_ssize_t curarg = Py_SIZE(methinfo) - 1;
    Py_ssize_t maxarg = nargs;
    Py_ssize_t argSize;

    assert(byref != NULL);

    if (count != -1) {
        if (maxarg - argoffset != count) {
            PyErr_Format(PyExc_ValueError,
                         "Wrong number of variadic arguments, need %ld, got %ld", count,
                         maxarg - argoffset);
            return -1;
        }
    }

    struct _PyObjC_ArgDescr* argType = methinfo->argtype[Py_SIZE(methinfo) - 1];
    assert(argType != NULL);

    argSize = PyObjCRT_SizeOfType(argType->type);

    if (count == -1) {
        if (argType->type[0] != _C_ID) {
            PyErr_Format(
                PyExc_TypeError,
                "variadic null-terminated arrays only supported for type '%c', not '%s'",
                _C_ID, argType->type);
            return -1;
        }
    }

    for (; argoffset < maxarg; curarg++, argoffset++) {
        byref[curarg] = PyMem_Malloc(argSize);
        if (unlikely(byref[curarg] == NULL)) { // LCOV_BR_EXCL_LINE
            return -1;                         // LCOV_EXCL_LINE
        }
        if (depythonify_c_value(argType->type, args[argoffset], byref[curarg]) < 0) {
            PyMem_Free(byref[curarg]);
            byref[curarg] = NULL;
            return -1;
        }

        values[curarg]  = byref[curarg];
        arglist[curarg] = &ffi_type_pointer;
        *argCount       = MAX(*argCount, curarg);
    }
    byref[curarg]   = NULL;
    values[curarg]  = &byref[curarg];
    arglist[curarg] = &ffi_type_pointer;
    *argCount       = MAX(*argCount, curarg + 1);
    return curarg + 1;
}

/* This function decodes its arguments into Python values, then
 * calls the python method and finally encodes the return value
 */

enum closureType {
    PyObjC_Function,
    PyObjC_Method,
    PyObjC_Block,
};

typedef struct {
    PyObject*              callable;
    Py_ssize_t             argCount;
    PyObjCMethodSignature* methinfo;
    enum closureType       closureType;
} _method_stub_userdata;

static void
method_stub(ffi_cif* cif __attribute__((__unused__)), void* resp, void** args,
            void* _userdata)
{
    int                    err;
    PyObject*              seq;
    _method_stub_userdata* userdata      = (_method_stub_userdata*)_userdata;
    PyObject*              callable      = userdata->callable;
    PyObjCMethodSignature* methinfo      = userdata->methinfo;
    Py_ssize_t             methinfo_size = Py_SIZE(methinfo);
    Py_ssize_t             i, startArg;
    PyObject*              res         = NULL;
    PyObject*              v           = NULL;
    int                    have_output = 0;
    const char*            rettype;
    PyObject*              pyself = NULL;
    int                    cookie;
    Py_ssize_t             count;
    BOOL                   haveCountArg;
    PyObject*              insertArg = NULL;
    PyObject*              arglist[64];
    Py_ssize_t curArg = 1; /* Leave space for PY_VECTORCALL_ARGUMENTS_OFFSET */

    rettype = methinfo->rettype->type;
    if (unlikely(rettype == NULL)) { // LCOV_BR_EXCL_LINE
        // LCOV_EXCL_START
        PyErr_SetString(PyObjCExc_InternalError, "closure has NULL returntype");
        goto error;
        // LCOV_EXCL_STOP
    }

    PyGILState_STATE state = PyGILState_Ensure();

    if (unlikely(callable == NULL)) { // LCOV_BR_EXCL_LINE
        // LCOV_EXCL_START
        PyErr_SetString(PyObjCExc_InternalError, "Missing callable in closure object");
        goto error;
        // LCOV_EXCL_STOP
    }

    /* Avoid calling a PyObjCPythonSelector directly, it does
     * additional work that we don't need.
     */
    if (PyObjCBoundPythonSelector_Check(callable)) {
        insertArg = PyObjCBoundSelector_SELF(callable);
        Py_INCREF(insertArg);
        callable =
            ((PyObjCPythonSelector*)PyObjCBoundSelector_SELECTOR(callable))->callable;
    }

    if (userdata->closureType == PyObjC_Method) {
        startArg = 2;

        pyself = PyObjCObject_NewTransient(*(id*)args[0], &cookie);
        if (unlikely(pyself == NULL)) { // LCOV_BR_EXCL_LINE
            goto error;                 // LCOV_EXCL_LINE
        }

        pyself = PyObjC_AdjustSelf(pyself);
        if (unlikely(pyself == NULL)) { // LCOV_BR_EXCL_LINE
            goto error;                 // LCOV_EXCL_LINE
        }

        /* 'insertArg' is never true, the rest of the bridge
         * won't accept a bound method as a new selector.
         */
        assert(!insertArg);

        arglist[curArg++] = pyself;
        Py_INCREF(pyself);

    } else if (userdata->closureType == PyObjC_Block) {
        startArg = 1;
        pyself   = NULL;

        if (insertArg) {
            arglist[curArg++] = insertArg;
        }

    } else {
        startArg = 0;
        pyself   = NULL;

        if (insertArg) {
            arglist[curArg++] = insertArg;
        }
    }

    for (i = startArg; i < methinfo_size; i++) {

        const char* argtype = methinfo->argtype[i]->type;
        if (unlikely(argtype == NULL)) { // LCOV_BR_EXCL_LINE
            // LCOV_EXCL_START
            PyErr_SetString(PyObjCExc_InternalError, "closure has NULL argtype");
            goto error;
            // LCOV_EXCL_STOP
        }

        switch (*argtype) {

        case _C_INOUT:
            if (argtype[1] == _C_PTR) {
                have_output++;
            }
            /* FALL THROUGH */

        case _C_IN:
        case _C_CONST:
            if (argtype[1] == _C_PTR && argtype[2] == _C_VOID
                && methinfo->argtype[i]->ptrType == PyObjC_kPointerPlain) {
                /* A plain 'void*' that was marked up.
                 * This is wrong, but happens in the official metadata included
                 * with 10.5.x
                 */
                v = pythonify_c_value(argtype, args[i]);

            } else if (argtype[1] == _C_PTR || argtype[1] == _C_CHARPTR) {
                const char* resttype;

                if (argtype[1] == _C_PTR) { // LCOV_BR_EXCL_LINE
                    resttype = argtype + 2;
                } else {
                    resttype = gCharEncoding; // LCOV_EXCL_LINE
                }

                if (*(void**)args[i] == NULL) {
                    v = PyObjC_NULL;
                    Py_INCREF(v);

                } else {
                    switch (methinfo->argtype[i]->ptrType) {
                    case PyObjC_kPointerPlain:
                        v = pythonify_c_value(resttype, *(void**)args[i]);
                        break;

                    case PyObjC_kNullTerminatedArray:
                        v = pythonify_c_array_nullterminated(
                            resttype, *(void**)args[i],
                            methinfo->argtype[i]->alreadyRetained,
                            methinfo->argtype[i]->alreadyCFRetained);
                        break;

                    case PyObjC_kArrayCountInArg:
                        if (methinfo->argtype[i]->arrayArg < 0
                            || methinfo->argtype[i]->arrayArg >= Py_SIZE(methinfo)) {
                            PyErr_SetString(PyObjCExc_Error,
                                            "array size in invalid argument");
                            v = NULL;
                        } else {
                            count = extract_count(
                                methinfo->argtype[i]->arrayArg - (int)startArg,
                                methinfo->argtype[methinfo->argtype[i]->arrayArg]->type,
                                args[methinfo->argtype[i]->arrayArg]);
                            if (count == -1) {
                                v = NULL;
                            } else {
                                v = PyObjC_CArrayToPython2(
                                    resttype, *(void**)args[i], count,
                                    methinfo->argtype[i]->alreadyRetained,
                                    methinfo->argtype[i]->alreadyCFRetained);
                            }
                        }
                        break;

                    case PyObjC_kFixedLengthArray:
                        count = methinfo->argtype[i]->arrayArg;
                        if (count < 0) {
                            PyErr_SetString(PyObjCExc_Error, "array with negative size");
                            v = NULL;
                        } else {
                            v = PyObjC_CArrayToPython2(
                                resttype, *(void**)args[i], count,
                                methinfo->argtype[i]->alreadyRetained,
                                methinfo->argtype[i]->alreadyCFRetained);
                        }
                        break;

                    case PyObjC_kVariableLengthArray:
                        v = PyObjCVarList_New(resttype, *(void**)args[i]);
                        break;

                    case PyObjC_kDerefResultPointer:
                        PyErr_SetString(PyObjCExc_Error,
                                        "using 'deref_result_pointer' for an argument");
                        v = NULL;
                        break;
                    }
                }

            } else {
                v = pythonify_c_value(argtype + 1, args[i]);
            }
            break;

        case _C_OUT:
            if (argtype[1] == _C_PTR || argtype[1] == _C_CHARPTR) {
                have_output++;
            }

            if (userdata->argCount == methinfo_size - 1) {
                /* Python method has parameters for the output
                 * arguments as well, pass a placeholder value.
                 */
                if (*(void**)(args[i]) == NULL) {
                    v = PyObjC_NULL;
                } else {
                    v = Py_None;
                }
                Py_INCREF(v);
            } else {
                /* Skip output parameter */
                /* XXX: Verify that this cannot happen */
                continue; // LCOV_EXCL_LINE
            }
            break;

        case _C_CHARPTR:
            if (*(void**)args[i] == NULL) {
                v = PyObjC_NULL;
                Py_INCREF(v);
            } else {
                switch (methinfo->argtype[i]->ptrType) {
                case PyObjC_kPointerPlain:
                    /* Pythonify as a null terminated string. This is not consistent with
                     * how _C_PTR + _C_CHR is handled, but is long standing behaviour.
                     */
                    v = pythonify_c_value(argtype, args[i]);
                    break;

                case PyObjC_kNullTerminatedArray:
                    v = pythonify_c_array_nullterminated(
                        gCharEncoding, *(void**)args[i],
                        methinfo->argtype[i]->alreadyRetained,
                        methinfo->argtype[i]->alreadyCFRetained);
                    break;

                case PyObjC_kArrayCountInArg:
                    if (methinfo->argtype[i]->arrayArg < 0
                        || methinfo->argtype[i]->arrayArg >= Py_SIZE(methinfo)) {
                        PyErr_SetString(PyObjCExc_Error,
                                        "array size in invalid argument");
                        v = NULL;
                    } else {
                        count = extract_count(
                            methinfo->argtype[i]->arrayArg - (int)startArg,
                            methinfo->argtype[methinfo->argtype[i]->arrayArg]->type,
                            args[methinfo->argtype[i]->arrayArg]);

                        if (count == -1) {
                            v = NULL;

                        } else {
                            v = PyBytes_FromStringAndSize(*(void**)args[i], count);
                        }
                    }
                    break;

                case PyObjC_kFixedLengthArray:
                    count = methinfo->argtype[i]->arrayArg;
                    v     = PyBytes_FromStringAndSize(*(void**)args[i], count);
                    break;

                case PyObjC_kVariableLengthArray:
                    v = PyObjCVarList_New(gCharEncoding, *(void**)args[i]);
                    break;
                case PyObjC_kDerefResultPointer:
                    PyErr_SetString(PyObjCExc_Error,
                                    "using 'deref_result_pointer' for an argument");
                    v = NULL;
                    break;
                }
            }
            break;

        case _C_PTR:
            if (argtype[1] == _C_UNDEF && methinfo->argtype[i]->callable) {
                v = PyObjCFunc_WithMethodSignature(NULL, *(void**)args[i],
                                                   methinfo->argtype[i]->callable);
                break;
            };
            /* Fallthrough */

        default:
            v = pythonify_c_value(argtype, args[i]);

            if (v != NULL && unlikely(PyObjCObject_Check(v) && PyObjCObject_IsBlock(v))) {
                PyObjCMethodSignature* block_methinfo = PyObjCObject_GetBlockSignature(v);
                if (unlikely(block_methinfo == NULL)) {
                    /* Value is an (Objective-)C block for which we don't have a Python
                     * signature
                     *
                     * 1) Try to extract from the metadata system
                     * 2) Try to extract from the ObjC runtime
                     *
                     * Both systems may not have the required information.
                     */

                    if (methinfo->argtype[i]->callable != NULL) {
                        PyObjCMethodSignature* tmp = PyObjCObject_SetBlockSignature(
                            v, methinfo->argtype[i]->callable);
                        assert(tmp != NULL);
                        Py_CLEAR(tmp);

                    } else {
                        id objc_object = PyObjCObject_OBJECT(v);
                        assert(objc_object != nil);
                        const char* signature = PyObjCBlock_GetSignature(objc_object);
                        if (signature != NULL) {
                            PyObjCMethodSignature* sig =
                                PyObjCMethodSignature_WithMetaData(signature, NULL, YES);

                            if (unlikely(sig == NULL)) { // LCOV_BR_EXCL_LINE
                                // LCOV_EXCL_START
                                Py_DECREF(v);
                                v = NULL;
                                // LCOV_EXCL_STOP
                            } else { // LCOV_EXCL_LINE
                                PyObjCMethodSignature* tmp =
                                    PyObjCObject_SetBlockSignature(v, sig);
                                assert(tmp != NULL);
                                Py_CLEAR(tmp);
                                Py_DECREF(sig);
                            }
                        }
                    }
                } else {
                    Py_DECREF(block_methinfo);
                }
            }
        }

        if (v == NULL) {
            for (Py_ssize_t j = 1; j < curArg; j++) {
                Py_DECREF(arglist[j]);
            }
            goto error;
        }

        arglist[curArg] = v;
        curArg++;
        v = NULL;
    }

    res = PyObject_Vectorcall(callable, arglist + 1,
                              ((size_t)(curArg - 1)) | PY_VECTORCALL_ARGUMENTS_OFFSET,
                              NULL);
    for (Py_ssize_t j = 1; j < curArg; j++) {
        Py_DECREF(arglist[j]);
    }

    if (res == NULL) {
        goto error;
    }

    if (likely(!have_output)) {
        if (*rettype != _C_VOID) {
            const char* unqualified_type = PyObjCRT_SkipTypeQualifiers(rettype);

            if (unlikely(unqualified_type[0] == _C_PTR
                         || unqualified_type[0] == _C_CHARPTR)) {
                const char* rest = unqualified_type + 1;
                if (*unqualified_type == _C_CHARPTR) {
                    rest = gCharEncoding;
                }

                if (res == PyObjC_NULL) {
                    *(void**)resp = NULL;

                } else {
                    switch (methinfo->rettype->ptrType) {
                    case PyObjC_kPointerPlain:
                        err = depythonify_c_return_value(unqualified_type, res, resp);
                        if (err == -1) {
                            goto error;
                        }
                        break;

                    case PyObjC_kFixedLengthArray:
                        count = methinfo->rettype->arrayArg;
                        err   = depythonify_c_return_array_count(
                            rest, count, res, resp, methinfo->rettype->alreadyRetained,
                            methinfo->rettype->alreadyCFRetained);
                        if (err == -1) {
                            goto error;
                        }
                        break;

                    case PyObjC_kVariableLengthArray:
                        err = depythonify_c_return_array_count(
                            rest, -1, res, resp, methinfo->rettype->alreadyRetained,
                            methinfo->rettype->alreadyCFRetained);
                        if (err == -1) {
                            goto error;
                        }
                        break;

                    case PyObjC_kNullTerminatedArray:
                        err = depythonify_c_return_array_nullterminated(
                            rest, res, resp, methinfo->rettype->alreadyRetained,
                            methinfo->rettype->alreadyCFRetained);
                        if (err == -1) {
                            goto error;
                        }
                        break;

                    case PyObjC_kArrayCountInArg:
                        /* We don't have output arguments, thus can calculate the response
                         * immediately */
                        if (methinfo->rettype->arrayArg < 0
                            || methinfo->rettype->arrayArg >= Py_SIZE(methinfo)) {
                            PyErr_SetString(PyObjCExc_Error,
                                            "array size in invalid argument");
                            goto error;
                        }
                        count = extract_count(
                            methinfo->rettype->arrayArg - (int)startArg,
                            methinfo->argtype[methinfo->rettype->arrayArg]->type,
                            args[methinfo->rettype->arrayArg]);
                        if (unlikely(count == -1
                                     && PyErr_Occurred())) { // LCOV_BR_EXCL_LINE
                            goto error;
                        }
                        err = depythonify_c_return_array_count(
                            rest, count, res, resp, methinfo->rettype->alreadyRetained,
                            methinfo->rettype->alreadyCFRetained);
                        if (err == -1) {
                            goto error;
                        }
                        break;
                    case PyObjC_kDerefResultPointer:
                        PyErr_SetString(PyObjCExc_Error,
                                        "'deref_result_pointer' for a callable "
                                        "implemented in python is not supported ");
                        goto error;
                    }
                }

            } else {
                err = depythonify_c_return_value(rettype, res, resp);

                if (methinfo->rettype->alreadyRetained) {
                    /* Must return a 'new' instead of a borrowed
                     * reference.
                     */
                    [(*(id*)resp) retain];

                } else if (methinfo->rettype->alreadyCFRetained) {
                    /* Must return a 'new' instead of a borrowed
                     * reference.
                     */
                    CFRetain((*(id*)resp));

                } else if (*rettype == _C_ID) {
                    /* Return value is a borrowed reference */
                    [[(*(id*)resp) retain] autorelease];
                }

                if (err == -1) {
                    if (res == Py_None) {
                        if (userdata->closureType == PyObjC_Method) {
                            PyErr_Format(PyExc_ValueError,
                                         "%s: returned None, expecting "
                                         "a value",
                                         sel_getName(*(SEL*)args[1]));
                        } else {
                            PyErr_Format(PyExc_ValueError,
                                         "%R: returned None, expecting "
                                         "a value",
                                         userdata->callable);
                        }
                    }
                    goto error;
                }
            }

        } else {
            if (res != Py_None) {
                if (userdata->closureType == PyObjC_Method) {
                    PyErr_Format(PyExc_ValueError,
                                 "%s: did not return None, expecting "
                                 "void return value",
                                 sel_getName(*(SEL*)args[1]));
                } else {
                    PyErr_Format(PyExc_ValueError,
                                 "%R: did not return None, expecting "
                                 "void return value",
                                 userdata->callable);
                }
                goto error;
            }
        }

    } else {
        /* We have some output parameters, locate them and encode
         * their values
         */
        Py_ssize_t idx;
        PyObject*  real_res;

        if (*rettype == _C_VOID && have_output == 1) {
            /* Special case: the python method returned only
             * the return value, not a tuple.
             */

            for (i = startArg; i < Py_SIZE(methinfo); i++) {
                const char* argtype = methinfo->argtype[i]->type;

                switch (*argtype) {
                case _C_INOUT:
                case _C_OUT:
                    if (argtype[1] == _C_PTR) {
                        argtype += 2;
                    } else if (likely(argtype[1] == _C_CHARPTR)) { // LCOV_BR_EXCL_LINE
                        argtype = gCharEncoding;
                    } else {
                        /* Should never happen in practice */
                        continue; // LCOV_EXCL_LINE
                    }
                    break;
                default:
                    /* The methinfo object won't have type modifiers
                     * for plain types. The case is left in just in case...
                     */
                    continue; // LCOV_EXCL_LINE
                }

                if (*(void**)args[i] == NULL) {
                    break;
                }

                switch (methinfo->argtype[i]->ptrType) {
                case PyObjC_kPointerPlain: {
                    /* XXX: Using is_uniquely_referenced is dodgy, and fails with
                     *      the freethreaded build (hence defining the value to 1 there)
                     *
                     *      What this tries to accomplish is twofold:
                     *      1) Ensure that the value stays alive long enough for
                     *         the caller to see and use it;
                     *      2) Don't retain+autorelease when the value will stay
                     *         alive.
                     *
                     *      The 'value' here is the one converted to ObjC, not the
                     *      python value we're testing here!
                     *
                     *      Just using 'retain+autorelease' is probably better,
                     *      possibly use ``objc_retainAutoreleaseReturnValue()`` from
                     *      the ARC runtime for the return value (although I'm far
                     *      from convinced that moment that this will actually do
                     *      anything useful).
                     */
                    bool is_uniquely_referenced = (
#ifdef Py_GIL_DISABLED
                        1 /* PyUnstable_Object_IsUniquelyReferenced(res) */
#else
                        Py_REFCNT(res) == 1
#endif
                    );

                    err = depythonify_c_value(argtype, res, *(void**)args[i]);

                    if (err == -1) {
                        goto error;
                    }

                    if (argtype[0] == _C_ID) {
                        if (methinfo->argtype[i]->alreadyRetained) {
                            [**(id**)args[i] retain];
                        } else if (methinfo->argtype[i]->alreadyCFRetained) {
                            CFRetain(**(id**)args[i]);
                        } else if (is_uniquely_referenced) {
                            /* make sure return value doesn't die before
                             * the caller can get its hands on it.
                             */
                            [[**(id**)args[i] retain] autorelease];
                        }
                    }
                } break;

                case PyObjC_kNullTerminatedArray:
                    count = c_array_nullterminated_size(res, &seq);

                    if (count == -1) {
                        goto error;
                    }

                    err = depythonify_c_array_nullterminated(
                        argtype, count, seq, *(void**)args[i],
                        methinfo->argtype[i]->alreadyRetained,
                        methinfo->argtype[i]->alreadyCFRetained);
                    Py_DECREF(seq);
                    if (err == -1) {
                        goto error;
                    }

                    break;

                case PyObjC_kArrayCountInArg:
                    /* XXX: This needs to be  in a second pass, the 'count' may
                     *      not be converted yet if it is also an _C_OUT pointer.
                     */
                    if (methinfo->argtype[i]->arrayArgOut < 0
                        || methinfo->argtype[i]->arrayArgOut >= Py_SIZE(methinfo)) {
                        PyErr_SetString(PyObjCExc_Error,
                                        "array size in invalid argument");
                        goto error;
                    }
                    count = extract_count(
                        methinfo->argtype[i]->arrayArgOut - (int)startArg,
                        methinfo->argtype[methinfo->argtype[i]->arrayArgOut]->type,
                        args[methinfo->argtype[i]->arrayArgOut]);

                    if (count == -1) {
                        goto error;
                    }

                    err = depythonify_c_array_count(
                        argtype, count, NO, res, *(void**)args[i],
                        methinfo->argtype[i]->alreadyRetained,
                        methinfo->argtype[i]->alreadyCFRetained);
                    if (err == -1) {
                        goto error;
                    }
                    break;

                case PyObjC_kFixedLengthArray:
                    count = methinfo->argtype[i]->arrayArg;
                    if (count < 0) {
                        PyErr_SetString(PyObjCExc_Error,
                                        "metadata specified negative size for argument");
                        goto error;
                    }
                    err = depythonify_c_array_count(
                        argtype, count, YES, res, *(void**)args[i],
                        methinfo->argtype[i]->alreadyRetained,
                        methinfo->argtype[i]->alreadyCFRetained);
                    if (err == -1) {
                        goto error;
                    }
                    break;

                case PyObjC_kVariableLengthArray:
                    err = depythonify_c_array_count(
                        argtype, -1, YES, res, *(void**)args[i],
                        methinfo->argtype[i]->alreadyRetained,
                        methinfo->argtype[i]->alreadyCFRetained);
                    if (err == -1) {
                        goto error;
                    }
                    break;
                case PyObjC_kDerefResultPointer:
                    // LCOV_EXCL_START
                    PyErr_SetString(PyObjCExc_Error,
                                    "using 'deref_result_pointer' for an argument value");
                    goto error;
                    // LCOV_EXCL_STOP
                }

                break;
            }
            Py_CLEAR(res);

            PyGILState_Release(state);
            return;
        }

        if (*rettype != _C_VOID) {
            if (!PyTuple_Check(res) || PyTuple_Size(res) != have_output + 1) {
                PyErr_Format(PyExc_TypeError, "%s: Need tuple of %d arguments as result",
                             sel_getName(*(SEL*)args[1]), have_output + 1);
                goto error;
            }

            real_res = PyTuple_GET_ITEM(res, 0);
            idx      = 1;

            const char* unqualified_type = PyObjCRT_SkipTypeQualifiers(rettype);
            if (unqualified_type[0] == _C_PTR || unqualified_type[0] == _C_CHARPTR) {
                const char* resttype = unqualified_type + 1;
                if (unqualified_type[0] == _C_CHARPTR) { // LCOV_BR_EXCL_LINE
                    resttype = gCharEncoding;            // LCOV_EXCL_LINE
                } // LCOV_EXCL_LINE

                if (real_res == PyObjC_NULL) {
                    *(void**)resp = NULL;

                } else {
                    switch (methinfo->rettype->ptrType) {
                    case PyObjC_kPointerPlain:

                        err =
                            depythonify_c_return_value(unqualified_type, real_res, resp);

                        if (err == -1) {
                            goto error;
                        }
                        break;

                    case PyObjC_kFixedLengthArray:
                        count = methinfo->rettype->arrayArg;
                        err   = depythonify_c_return_array_count(
                            resttype, count, real_res, resp,
                            methinfo->rettype->alreadyRetained,
                            methinfo->rettype->alreadyCFRetained);

                        if (err == -1) {
                            goto error;
                        }
                        break;

                    case PyObjC_kVariableLengthArray:
                        err = depythonify_c_return_array_count(
                            resttype, -1, real_res, resp,
                            methinfo->rettype->alreadyRetained,
                            methinfo->rettype->alreadyCFRetained);

                        if (err == -1) {
                            goto error;
                        }
                        break;

                    case PyObjC_kNullTerminatedArray:
                        err = depythonify_c_return_array_nullterminated(
                            resttype, real_res, resp, methinfo->rettype->alreadyRetained,
                            methinfo->rettype->alreadyCFRetained);

                        if (err == -1) {
                            goto error;
                        }
                        break;

                    case PyObjC_kArrayCountInArg:
#if 0
                        if (*PyObjCRT_SkipTypeQualifiers(
                                methinfo->argtype[methinfo->rettype->arrayArg]->type)
                            != _C_PTR) {
                            if (methinfo->rettype->arrayArg < 0 || methinfo->rettype->arrayArg >= Py_SIZE(methinfo)) {
                                PyErr_SetString(PyObjCExc_Error, "array size in invalid argument");
                                goto error;
                            }
                            count = extract_count(
                                methinfo->rettype->arrayArg-(int)startArg,
                                methinfo->argtype[methinfo->rettype->arrayArg]->type,
                                args[methinfo->rettype->arrayArg]);

                            if (count == -1 && PyErr_Occurred()) {
                                goto error;
                            }
                            err = depythonify_c_return_array_count(
                                resttype, count, real_res, resp,
                                methinfo->rettype->alreadyRetained,
                                methinfo->rettype->alreadyCFRetained);
                            if (err == -1) {
                                goto error;
                            }
                        } else {
                            /* Wait until after the arguments have been depythonified */
                            *(void**)resp = NULL;
                        }
#else
                        /* Wait until after the arguments have been depythonified */
                        *(void**)resp = NULL;
#endif
                        break;
                    case PyObjC_kDerefResultPointer:
                        PyErr_SetString(PyObjCExc_Error,
                                        "'deref_result_pointer' for a callable "
                                        "implemented in python is not supported ");
                        goto error;
                    }
                }

            } else {
                bool is_uniquely_referenced = (
#ifdef Py_GIL_DISABLED
                    1 /* PyUnstable_Object_IsUniquelyReferenced(real_res) */
#else
                    Py_REFCNT(res) == 1
#endif
                );
                err = depythonify_c_return_value(rettype, real_res, resp);
                if (err == -1) {
                    if (real_res == Py_None) {
                        PyErr_Format(PyExc_ValueError,
                                     "%s: returned None, expecting "
                                     "a value",
                                     sel_getName(*(SEL*)args[1]));
                    }
                    goto error;
                }

                if (methinfo->rettype->type[0] == _C_ID) {
                    if (methinfo->rettype->alreadyRetained) {
                        /* Must return a 'new' instead of a borrowed
                         * reference.
                         */
                        [(*(id*)resp) retain];

                    } else if (methinfo->rettype->alreadyCFRetained) {
                        CFRetain(*(id*)resp);

                    } else if (is_uniquely_referenced) {
                        /* make sure return value doesn't die before
                         * the caller can get its hands on it.
                         */
                        [[(*(id*)resp) retain] autorelease];
                    }
                }
            }
        } else {
            if (!PyTuple_Check(res) || PyTuple_Size(res) != have_output) {
                PyErr_Format(PyExc_TypeError, "%s: Need tuple of %d arguments as result",
                             sel_getName(*(SEL*)args[1]), have_output);
                goto error;
            }
            real_res = NULL;
            idx      = 0;
        }

        haveCountArg = NO;
        for (i = startArg; i < Py_SIZE(methinfo); i++) {
            const char* argtype = methinfo->argtype[i]->type;

            switch (*argtype) {
            case _C_INOUT:
            case _C_OUT:
                if (argtype[1] == _C_PTR) {
                    argtype += 2;
                } else if (argtype[1] == _C_CHARPTR) {
                    argtype = gCharEncoding;
                } else {
                    continue; // LCOV_EXCL_LINE
                }
                break;
            default:
                continue;
            }

            if (*(void**)args[i] == NULL) {
                idx++;
                continue;
            }

            switch (methinfo->argtype[i]->ptrType) {
            case PyObjC_kPointerPlain: {
                bool is_uniquely_referenced = (
#ifdef Py_GIL_DISABLED
                    1 /* PyUnstable_Object_IsUniquelyReferenced(PyTuple_GET_ITEM(res,
                         idx)) */
#else
                    Py_REFCNT(res) == 1
#endif
                );
                err = depythonify_c_value(argtype, PyTuple_GET_ITEM(res, idx++),
                                          *(void**)args[i]);
                if (err == -1) {
                    goto error;
                }

                if (argtype[0] == _C_ID) {
                    if (methinfo->argtype[i]->alreadyRetained) {
                        [**(id**)args[i] retain];

                    } else if (methinfo->argtype[i]->alreadyCFRetained) {
                        CFRetain(**(id**)args[i]);

                    } else if (is_uniquely_referenced) {
                        /* make sure return value doesn't die before
                         * the caller can get its hands on it.
                         */
                        [[**(id**)args[i] retain] autorelease];
                    }
                }
            } break;

            case PyObjC_kNullTerminatedArray:
                count = c_array_nullterminated_size(PyTuple_GET_ITEM(res, idx++), &seq);
                if (count == -1) {
                    goto error;
                }

                err = depythonify_c_array_nullterminated(
                    argtype, count, seq, *(void**)args[i],
                    methinfo->argtype[i]->alreadyRetained,
                    methinfo->argtype[i]->alreadyCFRetained);
                Py_DECREF(seq);
                if (err == -1) {
                    goto error;
                }
                break;

            case PyObjC_kArrayCountInArg:
                if (methinfo->argtype[i]->arraySizeInRetval) {
                    count = extract_count(-1, methinfo->rettype->type, resp);
                    if (count == -1 && PyErr_Occurred())
                        goto error;

                    err = depythonify_c_array_count(
                        argtype, count, NO, PyTuple_GET_ITEM(res, idx++),
                        *(void**)args[i], methinfo->argtype[i]->alreadyRetained,
                        methinfo->argtype[i]->alreadyCFRetained);
                    if (err == -1) {
                        goto error;
                    }

                } else {
                    haveCountArg = YES;
                    idx++;
                }
                break;

            case PyObjC_kFixedLengthArray:
                if (methinfo->argtype[i]->arraySizeInRetval) {
                    count = extract_count(-1, methinfo->rettype->type, resp);
                    if (count == -1 && PyErr_Occurred())
                        goto error;

                } else {
                    count = methinfo->argtype[i]->arrayArg;
                    if (count < 0) {
                        PyErr_SetString(PyObjCExc_Error,
                                        "metadata specified negative size for argument");
                        goto error;
                    }
                }
                err = depythonify_c_array_count(
                    argtype, count, YES, PyTuple_GET_ITEM(res, idx++), *(void**)args[i],
                    methinfo->argtype[i]->alreadyRetained,
                    methinfo->argtype[i]->alreadyCFRetained);
                if (err == -1) {
                    goto error;
                }
                break;

            case PyObjC_kVariableLengthArray:
                if (methinfo->argtype[i]->arraySizeInRetval) {
                    count = extract_count(-1, methinfo->rettype->type, resp);
                    if (count == -1 && PyErr_Occurred())
                        goto error;

                } else {
                    count = -1;
                }
                err = depythonify_c_array_count(
                    argtype, count, YES, PyTuple_GET_ITEM(res, idx++), *(void**)args[i],
                    methinfo->argtype[i]->alreadyRetained,
                    methinfo->argtype[i]->alreadyCFRetained);
                if (err == -1) {
                    goto error;
                }
                break;
            case PyObjC_kDerefResultPointer:
                PyErr_SetString(PyObjCExc_Error,
                                "using 'deref_result_pointer' for an argument");
                goto error;
            }
        }
        if (unlikely(haveCountArg)) {
            if (real_res == NULL) {
                idx = 0;
            } else {
                idx = 1;
            }
            for (i = startArg; i < Py_SIZE(methinfo); i++) {
                const char* argtype = methinfo->argtype[i]->type;

                switch (*argtype) {
                case _C_INOUT:
                case _C_OUT:
                    if (argtype[1] == _C_PTR) {
                        argtype += 2;
                    } else if (argtype[1] == _C_CHARPTR) {
                        argtype = gCharEncoding;
                    } else { // LCOV_BR_EXCL_LINE
                        /* XXX: Validate that metadata builder never
                         *      creates value like this.
                         */
                        continue; // LCOV_EXCL_LINE
                    }
                    break;
                default:
                    continue;
                }

                if (*(void**)args[i] == NULL) {
                    idx++;
                    continue;
                }

                switch (methinfo->argtype[i]->ptrType) {
                case PyObjC_kPointerPlain:
                case PyObjC_kNullTerminatedArray:
                case PyObjC_kFixedLengthArray:
                case PyObjC_kVariableLengthArray:
                case PyObjC_kDerefResultPointer:
                    idx++;
                    break;

                case PyObjC_kArrayCountInArg:
                    if (methinfo->argtype[i]->arrayArgOut < 0
                        || methinfo->argtype[i]->arrayArgOut >= Py_SIZE(methinfo)) {
                        PyErr_SetString(PyObjCExc_Error,
                                        "array size in invalid argument");
                        goto error;
                    }
                    count = extract_count(
                        methinfo->argtype[i]->arrayArgOut - (int)startArg,
                        methinfo->argtype[methinfo->argtype[i]->arrayArgOut]->type,
                        args[methinfo->argtype[i]->arrayArgOut]);
                    if (count == -1) {
                        goto error;
                    }
                    err = depythonify_c_array_count(
                        argtype, count, NO, PyTuple_GET_ITEM(res, idx++),
                        *(void**)args[i], methinfo->argtype[i]->alreadyRetained,
                        methinfo->argtype[i]->alreadyCFRetained);
                    if (err == -1) {
                        goto error;
                    }
                    break;
                }
            }
        }

        if (*rettype != _C_VOID) {
            const char* unqualified = PyObjCRT_SkipTypeQualifiers(rettype);
            if (unqualified[0] == _C_PTR || unqualified[0] == _C_CHARPTR) {
                if (methinfo->rettype->ptrType == PyObjC_kArrayCountInArg) {
                    const char* rest = unqualified + 1;
                    if (unqualified[0] == _C_CHARPTR) {
                        rest = gCharEncoding;
                    }

                    if (real_res == PyObjC_NULL) {
                        *(void**)resp = NULL;
                    } else {
                        if (methinfo->rettype->arrayArg < 0
                            || methinfo->rettype->arrayArg >= Py_SIZE(methinfo)) {
                            PyErr_SetString(PyObjCExc_Error,
                                            "array size in invalid argument");
                            goto error;
                        }
                        count = extract_count(
                            methinfo->rettype->arrayArg - (int)startArg,
                            methinfo->argtype[methinfo->rettype->arrayArg]->type,
                            args[methinfo->rettype->arrayArg]);

                        if (count == -1) {
                            assert(PyErr_Occurred());
                            goto error;
                        }

                        err = depythonify_c_return_array_count(
                            rest, count, real_res, resp,
                            methinfo->rettype->alreadyRetained,
                            methinfo->rettype->alreadyCFRetained);
                        if (err == -1) {
                            goto error;
                        }
                    }
                }
            }
        }
    }
    Py_CLEAR(res);

    /* Do this at the end to ensure we work correctly when
     * 'res' is 'pyself' and 'pyself' those are the only
     * references from Python (that is, 'pyself' is a
     * "transient" reference.
     */
    if (pyself) {
        PyObjCObject_ReleaseTransient(pyself, cookie);
    }

    if (methinfo->initializer) {
        /* 'init' methods steal a reference to self,
         * and return a new reference.
         */
        if (*(id*)resp != *(id*)args[0]) {
            /* We cannot forward ownership */
            [*(id*)resp retain];
            [*(id*)args[0] release];
        }
    }

    PyGILState_Release(state);

    return;

error:
    Py_CLEAR(res);
    if (pyself) {
        PyObjCObject_ReleaseTransient(pyself, cookie);
    }
    PyObjCErr_ToObjCWithGILState(&state);

#undef SET_ARG
}

/*
 * Return an IMP that is suitable for forwarding a method with the specified
 * signature from Objective-C to Python.
 *
 * Return -1 on incorrect 'callable', return -2 when the type of callable
 * cannot be processed.
 */

static Py_ssize_t
_argcount(PyObject* callable, BOOL* haveVarArgs, BOOL* haveVarKwds, BOOL* haveKwOnly,
          Py_ssize_t* defaultCount)
{
    PyCodeObject* func_code;

    if (PyObjC_is_pyfunction(callable) || PyObjC_is_pymethod(callable)) {
        func_code = PyObjC_get_code(callable);
        if (unlikely(func_code == NULL)) { // LCOV_BR_EXCL_LINE
            /* PyObjC_get_code always passes for function and
             * method objects.
             *
             * The test is mostly here to not crash when CPython's
             * implementation changes in unexpected ways.
             */
            return -2; // LCOV_EXCL_LINE
        }
        *haveVarArgs  = (func_code->co_flags & CO_VARARGS) != 0;
        *haveVarKwds  = (func_code->co_flags & CO_VARKEYWORDS) != 0;
        *haveKwOnly   = NO;
        *haveKwOnly   = (func_code->co_kwonlyargcount != PyObjC_num_kwdefaults(callable));
        *defaultCount = 0;

        *defaultCount = PyObjC_num_defaults(callable);
        if (unlikely(*defaultCount == -1)) { // LCOV_BR_EXCL_LINE
            /* Cannot fail for a builtin function or method */
            // LCOV_EXCL_START
            Py_DECREF(func_code);
            return -2;
            // LCOV_EXCL_STOP
        }

        Py_ssize_t argcount = func_code->co_argcount;
        Py_DECREF(func_code);

        if (PyObjC_is_pymethod(callable)) {
            /* Methods are always 'bound' */
            if (argcount == 0) {
                if (!*haveVarArgs) {
                    PyErr_SetString(PyExc_TypeError,
                                    "Method without positional arguments");
                    return -1;
                }
                return 0;
            }
            return argcount - 1;
        } else {
            return argcount;
        }

    } else if (PyObjCBoundSelector_Check(callable)) {
        return _argcount(PyObjCBoundSelector_SELECTOR(callable), haveVarArgs, haveVarKwds,
                         haveKwOnly, defaultCount)
               - 1;

    } else if (PyObjCPythonSelector_Check(callable)) {
        return _argcount(((PyObjCPythonSelector*)callable)->callable, haveVarArgs,
                         haveVarKwds, haveKwOnly, defaultCount);

    } else if (PyObjCNativeSelector_Check(callable)) {
        PyObjCMethodSignature* sig = PyObjCSelector_GetMetadata(callable);
        if (sig == NULL) { // LCOV_BR_EXCL_LINE
            return -2;     // LCOV_EXCL_LINE
        }
        Py_ssize_t result = Py_SIZE(sig) - 1;
        *haveVarArgs      = NO;
        *haveVarKwds      = NO;
        *haveKwOnly       = NO;
        *defaultCount     = 0;

        Py_DECREF(sig);
        return result;

    } else {
        /* Check if 'callable' is an object with an '__call__' method
         * implemented in Python.
         */
        PyObject* call = PyObject_GetAttr(callable, PyObjCNM___call__);
        if (call != NULL) {
            if (PyObjC_is_pyfunction(call) || PyObjC_is_pymethod(call)) {
                Py_ssize_t result =
                    _argcount(call, haveVarArgs, haveVarKwds, haveKwOnly, defaultCount);
                Py_CLEAR(call);
                return result;
            }
            Py_CLEAR(call);
        }

        /* XXX: This is not ideal, maybe just assume arbitrary callables will
         *      work (e.g. check for Py_TYPE(callable)->tp_call). We'll get an
         *      exception when the function is called with an invalid argument
         *      list anyway.
         */
        PyErr_Format(PyExc_TypeError,
                     "Cannot create native callable for instances of type %s",
                     Py_TYPE(callable)->tp_name);
        return -2;
    }
}

PyObjC_callback_function _Nullable PyObjCFFI_MakeFunctionClosure(
    PyObjCMethodSignature* methinfo, PyObject* callable)
{
    _method_stub_userdata*   stubUserdata;
    PyObjC_callback_function closure;

    assert(callable != NULL);

    stubUserdata = PyMem_Malloc(sizeof(*stubUserdata));
    if (unlikely(stubUserdata == NULL)) { // LCOV_BR_EXCL_LINE
        return NULL;                      // LCOV_EXCL_LINE
    }

    stubUserdata->methinfo = methinfo;
    Py_INCREF(methinfo);
    stubUserdata->closureType = PyObjC_Function;

    BOOL       haveVarArgs  = NO;
    BOOL       haveVarKwds  = NO;
    BOOL       haveKwOnly   = NO;
    Py_ssize_t defaultCount = 0;

    stubUserdata->argCount =
        _argcount(callable, &haveVarArgs, &haveVarKwds, &haveKwOnly, &defaultCount);
    if (stubUserdata->argCount <= -1) {
        Py_DECREF(methinfo);
        PyMem_Free(stubUserdata);
        return NULL;
    }

    if (haveKwOnly) {
        PyErr_Format(PyObjCExc_BadPrototypeError,
                     "%R has keyword-only arguments without defaults", callable);
        Py_DECREF(methinfo);
        PyMem_Free(stubUserdata);
        return NULL;
    }

    if (((stubUserdata->argCount - defaultCount) <= Py_SIZE(methinfo))
        && (stubUserdata->argCount >= Py_SIZE(methinfo))) {
        /* OK */

    } else if (((stubUserdata->argCount - defaultCount) <= Py_SIZE(methinfo))
               && haveVarArgs) {
        /* OK */

    } else {
        /* Wrong number of arguments, raise an error */
        PyErr_Format(PyObjCExc_BadPrototypeError,
                     "Objective-C expects %ld arguments, %R has %ld positional arguments",
                     Py_SIZE(methinfo), callable, stubUserdata->argCount);
        Py_DECREF(methinfo);
        PyMem_Free(stubUserdata);
        return NULL;
    }

    stubUserdata->callable = callable;
    Py_INCREF(stubUserdata->callable);

    closure = (PyObjC_callback_function)PyObjCFFI_MakeClosure(methinfo, method_stub,
                                                              stubUserdata);
    if (closure == NULL) {
        Py_DECREF(methinfo);
        assert(stubUserdata->callable != NULL);
        Py_DECREF(stubUserdata->callable);
        PyMem_Free(stubUserdata);
        return NULL;
    }

    return closure;
}

static Py_ssize_t
validate_callable_signature(PyObject* callable, PyObjCMethodSignature* methinfo)
{
    BOOL       haveVarArgs  = NO;
    BOOL       haveVarKwds  = NO;
    BOOL       haveKwOnly   = NO;
    Py_ssize_t defaultCount = 0;
    Py_ssize_t nargs;

    nargs = _argcount(callable, &haveVarArgs, &haveVarKwds, &haveKwOnly, &defaultCount);
    if (nargs <= -1) {
        return nargs;
    }

    if (haveKwOnly) {
        PyErr_Format(PyObjCExc_BadPrototypeError,
                     "%R has keyword-only arguments without defaults", callable);
        return -1;
    }

    if (((nargs - defaultCount) <= Py_SIZE(methinfo) - 1)
        && (nargs >= Py_SIZE(methinfo) - 1)) {
        /* OK */

    } else if (((nargs - defaultCount) <= Py_SIZE(methinfo) - 1) && haveVarArgs) {
        /* OK */
    } else {
        /* Wrong number of arguments, raise an error */
        if (defaultCount) {
            PyErr_Format(PyObjCExc_BadPrototypeError,
                         "Objective-C expects %ld arguments, %R has between %ld and %ld "
                         "positional arguments",
                         Py_SIZE(methinfo) - 2, callable, nargs - defaultCount - 1,
                         nargs - 1);
        } else {
            PyErr_Format(
                PyObjCExc_BadPrototypeError,
                "Objective-C expects %ld arguments, %R has %ld positional arguments",
                Py_SIZE(methinfo) - 2, callable, nargs - 1);
        }
        return -1;
    }

    return nargs;
}

IMP _Nullable PyObjCFFI_MakeIMPForSignature(PyObjCMethodSignature* methinfo,
                                            PyObject*              callable)
{
    _method_stub_userdata* stubUserdata;
    IMP                    closure;

    assert(callable != NULL);

    stubUserdata = PyMem_Malloc(sizeof(*stubUserdata));
    if (unlikely(stubUserdata == NULL)) { // LCOV_BR_EXCL_LINE
        return NULL;                      // LCOV_EXCL_LINE
    }

    stubUserdata->methinfo = methinfo;
    Py_INCREF(methinfo);
    stubUserdata->closureType = PyObjC_Method;

    stubUserdata->argCount = validate_callable_signature(callable, methinfo);
    if (stubUserdata->argCount == -1) {
        Py_DECREF(methinfo);
        PyMem_Free(stubUserdata);
        return NULL;
    } else if (stubUserdata->argCount == -2) {
        /* Cannot determine attributes, assume this is some
         * other callable with the correct signature.
         */
        PyErr_Clear();
        stubUserdata->argCount = Py_SIZE(methinfo) - 1;
    }

    stubUserdata->callable = callable;
    Py_INCREF(stubUserdata->callable);

    closure = PyObjCFFI_MakeClosure(methinfo, method_stub, stubUserdata);
    if (closure == NULL) {
        Py_DECREF(methinfo);
        assert(stubUserdata->callable != NULL);
        Py_DECREF(stubUserdata->callable);
        PyMem_Free(stubUserdata);
        return NULL;
    }

    return closure;
}

void
PyObjCFFI_FreeIMP(IMP imp)
{
    _method_stub_userdata* userdata = PyObjCFFI_FreeClosure(imp);

    if (userdata) {
        Py_XDECREF(userdata->methinfo);
        Py_DECREF(userdata->callable);
        PyMem_Free(userdata);
    }
}

IMP _Nullable PyObjCFFI_MakeIMPForPyObjCSelector(PyObjCSelector* aSelector)
{
    assert(PyObjCPythonSelector_Check(aSelector));
    PyObjCPythonSelector* pythonSelector = (PyObjCPythonSelector*)aSelector;
    return PyObjC_MakeIMP(pythonSelector->base.sel_class, (PyObject*)aSelector);
}

PyObjCBlockFunction _Nullable PyObjCFFI_MakeBlockFunction(PyObjCMethodSignature* methinfo,
                                                          PyObject*              callable)
{
    _method_stub_userdata* stubUserdata;
    PyObjCBlockFunction    closure;

    assert(callable != NULL);

    stubUserdata = PyMem_Malloc(sizeof(*stubUserdata));
    if (unlikely(stubUserdata == NULL)) { // LCOV_BR_EXCL_LINE
        return NULL;                      // LCOV_EXCL_LINE
    }

    stubUserdata->methinfo = methinfo;
    Py_INCREF(methinfo);

    stubUserdata->closureType = PyObjC_Block;

    assert(callable != NULL);
    BOOL       haveVarArgs = NO;
    BOOL       haveVarKwds = NO;
    BOOL       haveKwOnly  = NO;
    Py_ssize_t defaultCount;

    stubUserdata->argCount =
        _argcount(callable, &haveVarArgs, &haveVarKwds, &haveKwOnly, &defaultCount);

    if (stubUserdata->argCount <= -1) {
        Py_DECREF(methinfo);
        PyMem_Free(stubUserdata);
        return NULL;
    }

    if (haveKwOnly) {
        PyErr_Format(PyObjCExc_BadPrototypeError,
                     "%R has keyword-only arguments without defaults", callable);
        Py_DECREF(methinfo);
        PyMem_Free(stubUserdata);
        return NULL;
    }

    if (((stubUserdata->argCount - defaultCount) <= Py_SIZE(methinfo) - 1)
        && (stubUserdata->argCount >= Py_SIZE(methinfo) - 1) && !haveVarArgs
        && !haveVarKwds) {
        /* OK */

    } else if ((stubUserdata->argCount <= 1) && haveVarArgs) {
        /* OK */

    } else {
        /* Wrong number of arguments, raise an error */
        PyErr_Format(
            PyObjCExc_BadPrototypeError,
            "Objective-C expects %ld arguments, Python argument has %d arguments for %R",
            Py_SIZE(methinfo) - 1, stubUserdata->argCount, callable);
        Py_DECREF(methinfo);
        PyMem_Free(stubUserdata);
        return NULL;
    }

    stubUserdata->callable = callable;
    Py_INCREF(stubUserdata->callable);

    closure =
        (PyObjCBlockFunction)PyObjCFFI_MakeClosure(methinfo, method_stub, stubUserdata);

    if (closure == NULL) {
        Py_DECREF(methinfo);
        Py_DECREF(stubUserdata->callable);
        PyMem_Free(stubUserdata);
        return NULL;
    }

    return closure;
}

void
PyObjCFFI_FreeBlockFunction(PyObjCBlockFunction imp)
{
    _method_stub_userdata* userdata = PyObjCFFI_FreeClosure((IMP)imp);

    if (userdata) {
        Py_XDECREF(userdata->methinfo);
        Py_DECREF(userdata->callable);
        PyMem_Free(userdata);
    }
}

/* Count the number of arguments and their total size */
/* argument_size is not cleared and should be initialized to the amount of
 * bufferspace that will be allocated just before the argument array
 */
int
PyObjCFFI_CountArguments(PyObjCMethodSignature* methinfo, Py_ssize_t argOffset,
                         Py_ssize_t* byref_in_count, Py_ssize_t* byref_out_count,
                         Py_ssize_t* plain_count, Py_ssize_t* argbuf_len,
                         BOOL* variadicAllArgs)
{
    Py_ssize_t i;
    Py_ssize_t itemAlign;
    Py_ssize_t itemSize;

    *byref_in_count = *byref_out_count = *plain_count = 0;

    if (likely(methinfo->shortcut_signature)) {
        *argbuf_len += methinfo->shortcut_argbuf_size;
        *variadicAllArgs = NO;
        return 0;
    }

    for (i = argOffset; i < Py_SIZE(methinfo); i++) {
        assert(methinfo->argtype[i] != NULL);
        const char* argtype = methinfo->argtype[i]->type;
        assert(argtype != NULL);

        /*
         * The size and alignment of 'argtype' can always be determined because it
         * wouldn't have been possible to create the 'methinfo' object if the
         * type encoding is not valid.
         */
        if (methinfo->argtype[i]->printfFormat) {
            *variadicAllArgs = YES;
            *argbuf_len += sizeof(NSObject*) * 2;
        }

        switch (*argtype) {
        case _C_INOUT:
            if (argtype[1] == _C_PTR && PyObjCPointerWrapper_HaveWrapper(argtype + 1)) {
                (*plain_count)++;
                itemAlign = PyObjCRT_AlignOfType(argtype + 1);
                itemSize  = PyObjCRT_SizeOfType(argtype + 1);
                if (itemSize == -1) // LCOV_BR_EXCL_LINE
                    return -1;      // LCOV_EXCL_LINE

            } else if (argtype[1] == _C_PTR) {
                (*byref_out_count)++;
                (*byref_in_count)++;
                itemAlign = PyObjCRT_AlignOfType(argtype + 2);
                itemSize  = PyObjCRT_SizeOfType(argtype + 2);
                if (itemSize == -1) // LCOV_BR_EXCL_LINE
                    return -1;      // LCOV_EXCL_LINE

            } else if (argtype[1] == _C_CHARPTR) { // LCOV_BR_EXCL_LINE
                (*byref_out_count)++;
                (*byref_in_count)++;
                itemAlign = PyObjCRT_AlignOfType(gCharEncoding);
                itemSize  = PyObjCRT_SizeOfType(gCharEncoding);
                if (itemSize == -1) // LCOV_BR_EXCL_LINE
                    return -1;      // LCOV_EXCL_LINE

            } else {
                // LCOV_EXCL_START
                assert(0);
                PyErr_SetString(PyObjCExc_InternalError, "byref non-pointer");
                return -1;
                // LCOV_EXCL_STOP
            }

            *argbuf_len = align(*argbuf_len, itemAlign);
            (*argbuf_len) += itemSize;
            break;

        case _C_IN:
        case _C_CONST: /* XXX: Why _C_CONST, should that not be ignored instead of having
                          semantics here? */
            if (argtype[1] == _C_PTR && PyObjCPointerWrapper_HaveWrapper(argtype + 1)) {
                (*plain_count)++;
                itemAlign = PyObjCRT_AlignOfType(argtype + 1);
                itemSize  = PyObjCRT_SizeOfType(argtype + 1);
                if (itemSize == -1) // LCOV_BR_EXCL_LINE
                    return -1;      // LCOV_EXCL_LINE

            } else if (argtype[1] == _C_PTR) {
                (*byref_in_count)++;
                itemSize  = PyObjCRT_SizeOfType(argtype + 2);
                itemAlign = PyObjCRT_AlignOfType(argtype + 2);
                if (itemSize == -1) // LCOV_BR_EXCL_LINE
                    return -1;      // LCOV_EXCL_LINE

            } else if (argtype[1] == _C_CHARPTR) {
                (*byref_in_count)++;
                itemAlign = PyObjCRT_AlignOfType(gCharEncoding);
                itemSize  = PyObjCRT_SizeOfType(gCharEncoding);
                if (itemSize == -1) // LCOV_BR_EXCL_LINE
                    return -1;      // LCOV_EXCL_LINE

            } else {
                // LCOV_EXCL_START
                assert(0);
                PyErr_SetString(PyObjCExc_InternalError, "byref non-pointer");
                return -1;
                // LCOV_EXCL_STOP
            }

            *argbuf_len = align(*argbuf_len, itemAlign);
            (*argbuf_len) += itemSize;
            break;

        case _C_OUT:
            if (unlikely(argtype[1] == _C_PTR
                         && PyObjCPointerWrapper_HaveWrapper(argtype + 1))) {
                /* This matches code in PyObjCFFI_ParseArguments */
                (*plain_count)++;
                itemAlign = PyObjCRT_AlignOfType(argtype + 1);
                itemSize  = PyObjCRT_SizeOfType(argtype + 1);
                if (itemSize == -1) // LCOV_BR_EXCL_LINE
                    return -1;      // LCOV_EXCL_LINE

            } else if (argtype[1] == _C_PTR) {
                (*byref_out_count)++;
                itemSize  = PyObjCRT_SizeOfType(argtype + 2);
                itemAlign = PyObjCRT_AlignOfType(argtype + 2);
                if (itemSize == -1) // LCOV_BR_EXCL_LINE
                    return -1;      // LCOV_EXCL_LINE

            } else if (argtype[1] == _C_CHARPTR) {
                (*byref_out_count)++;
                itemAlign = PyObjCRT_AlignOfType(gCharEncoding);
                itemSize  = PyObjCRT_SizeOfType(gCharEncoding);
                if (itemSize == -1) // LCOV_BR_EXCL_LINE
                    return -1;      // LCOV_EXCL_LINE

            } else {
                // LCOV_EXCL_START
                assert(0);
                PyErr_SetString(PyObjCExc_InternalError, "byref non-pointer");
                return -1;
                // LCOV_EXCL_STOP
            }

            *argbuf_len = align(*argbuf_len, itemAlign);
            (*argbuf_len) += itemSize;
            break;

        case _C_STRUCT_B:
        case _C_UNION_B:
        case _C_ARY_B:
            (*plain_count)++;
            itemSize  = PyObjCRT_SizeOfType(argtype);
            itemAlign = PyObjCRT_AlignOfType(argtype);

            if (itemSize == -1) {
                return -1;
            }

            *argbuf_len = align(*argbuf_len, itemAlign);
            (*argbuf_len) += itemSize;
            break;

        default:
            itemSize  = PyObjCRT_SizeOfType(argtype);
            itemAlign = PyObjCRT_AlignOfType(argtype);
            if (itemSize == -1) {
                return -1;
            }
            *argbuf_len = align(*argbuf_len, itemAlign);
            (*argbuf_len) += itemSize;
            (*plain_count)++;
            break;
        }
    }

    return 0;
}

static void
imp_capsule_cleanup(PyObject* ptr)
{
    PyObjCFFI_FreeIMP((IMP)PyCapsule_GetPointer(ptr, "objc.__imp__"));
}

static void
block_capsule_cleanup(PyObject* ptr)
{
    [(id)(PyCapsule_GetPointer(ptr, "objc.__block__")) release];
}

Py_ssize_t
PyObjCFFI_ParseArguments(PyObjCMethodSignature* methinfo, Py_ssize_t argOffset,
                         PyObject* const* args, size_t nargs, Py_ssize_t argbuf_cur,
                         unsigned char* argbuf,
                         Py_ssize_t     argbuf_len
                         __attribute__((__unused__)), /* only used in debug builds */
                         void** byref, struct byref_attr* byref_attr, ffi_type** arglist,
                         void** values, Py_ssize_t* valueCount)
{
    Py_ssize_t py_arg = 0;
    Py_ssize_t i;
    void*      arg;
    Py_ssize_t count;
    PyObject*  seq;
    BOOL       have_counted_array = NO;
    PyObject*  printf_format      = NULL;
    Py_ssize_t sz;

    /* We have to do two passes over the argument array: the first to deal
     * with plain arguments, the second deals with arrays whose size is
     * the value of another argument.
     */

    Py_ssize_t meth_arg_count;
    *valueCount = 0;

    if (methinfo->variadic
        && (methinfo->null_terminated_array || (methinfo->arrayArg != -1))) {
        meth_arg_count = Py_SIZE(methinfo) - 1;

    } else {
        meth_arg_count = Py_SIZE(methinfo);
    }

    for (i = argOffset; i < meth_arg_count; i++) {

        int         error    = 0;
        PyObject*   argument = NULL;
        const char* argtype  = methinfo->argtype[i]->type;
        assert(argtype != NULL);

        if (unlikely(argtype[0] == _C_OUT
                     && ((argtype[1] == _C_PTR
                          && !PyObjCPointerWrapper_HaveWrapper(argtype + 1))
                         || (argtype[1] == _C_CHARPTR)))) {

            /* Just allocate room in argbuf and set that*/
            const char* resttype = argtype + 2;
            if (argtype[1] == _C_CHARPTR) {
                resttype = gCharEncoding;
            }

            argument = args[py_arg];
            py_arg++;
            byref[i] = NULL;

            if (argument == Py_None) {
                /* Fall through to the default
                 * behaviour
                 */
                error = 1; /* misuse of this flag ... */

            } else if (argument == PyObjC_NULL) {
                if (methinfo->argtype[i]->allowNULL) {
                    assert(byref != NULL);
                    byref[i]    = NULL;
                    arglist[i]  = &ffi_type_pointer;
                    values[i]   = byref + i;
                    *valueCount = i;

                    error = 0;

                } else {
                    PyErr_Format(PyExc_ValueError,
                                 "argument %ld isn't allowed to be NULL", i - argOffset);
                    error = -1;
                }

            } else {
                Py_buffer view;

                switch (methinfo->argtype[i]->ptrType) {
                case PyObjC_kVariableLengthArray:
                    error = 1;
                    break;
                case PyObjC_kFixedLengthArray:
                case PyObjC_kArrayCountInArg:
                    if (PyObject_GetBuffer(argument, &view, PyBUF_CONTIG) != -1) {
                        PyBuffer_Release(&view);
                        error = 1;
                        break;

                    } else {
                        PyErr_Clear();
                        /* FALL THROUGH */
                    }

                default:
                    PyErr_Format(PyExc_ValueError,
                                 "argument %ld must be None or objc.NULL", i - argOffset);
                    error = -1;
                }
            }

            if (error == -1) {
                return -1;

            } else if (error == 0) {
                continue;
            }

            switch (methinfo->argtype[i]->ptrType) {
            case PyObjC_kPointerPlain:
                argbuf_cur = align(argbuf_cur, PyObjCRT_AlignOfType(resttype));
                sz         = PyObjCRT_SizeOfType(resttype);
                byref[i]   = PyMem_Malloc(sz);
                if (unlikely(byref[i] == NULL)) { // LCOV_BR_EXCL_LINE
                    // LCOV_EXCL_START
                    PyErr_NoMemory();
                    return -1;
                    // LCOV_EXCL_STOP
                }

                arg = NULL;

                arglist[i]  = &ffi_type_pointer;
                values[i]   = byref + i;
                *valueCount = i;

                /* Clear the output buffer, just in case the called
                 * function doesn't write anything into the buffer.
                 */
                memset(byref[i], 0, sz);
                break;

            case PyObjC_kNullTerminatedArray:
                PyErr_SetString(PyExc_TypeError,
                                "NULL-terminated 'out' arguments are not supported");
                return -1;

            case PyObjC_kFixedLengthArray:
                count = methinfo->argtype[i]->arrayArg;
                if (count < 0) {
                    PyErr_SetString(PyObjCExc_Error, "array with negative size");
                    return -1;
                }
                if (PyObject_CheckBuffer(argument)) {
                    byref_attr[i].token = PyObjC_PythonToCArray(
                        YES, YES, resttype, argument, byref + i, &count,
                        &byref_attr[i].obj, &byref_attr[i].view);

                    if (byref_attr[i].token == -1) {
                        return -1;
                    }

                } else {
                    PyErr_Clear();

                    sz       = PyObjCRT_SizeOfType(resttype) * count;
                    byref[i] = PyMem_Malloc(sz);
                    if (unlikely(byref[i] == NULL)) { // LCOV_BR_EXCL_LINE
                        // LCOV_EXCL_START
                        PyErr_NoMemory();
                        return -1;
                        // LCOV_EXCL_STOP
                    }
                    memset(byref[i], 0, sz);
                }

                arglist[i]  = &ffi_type_pointer;
                values[i]   = byref + i;
                *valueCount = i;
                break;

            case PyObjC_kVariableLengthArray:
                if (PyObject_CheckBuffer(argument)) {
                    byref_attr[i].token = PyObjC_PythonToCArray(
                        YES, YES, resttype, argument, byref + i, NULL, &byref_attr[i].obj,
                        &byref_attr[i].view);

                    if (byref_attr[i].token == -1) {
                        return -1;
                    }

                } else {
                    PyErr_Format(
                        PyExc_TypeError,
                        "Need explicit buffer for variable-length array output argument");
                    return -1;
                }
                arglist[i]  = &ffi_type_pointer;
                values[i]   = byref + i;
                *valueCount = i;
                break;

            case PyObjC_kArrayCountInArg:
                have_counted_array = YES;
                break;
            case PyObjC_kDerefResultPointer:
                PyErr_SetString(PyObjCExc_Error,
                                "using 'deref_result_pointer' metadata for an argument");
                return -1;
            }

        } else {
            /* Encode argument, maybe after allocating space */

            if (argtype[0] == _C_OUT)
                argtype++;

            argument = args[py_arg];
            switch (*argtype) {
            case _C_STRUCT_B:
            case _C_ARY_B:
            case _C_UNION_B:
                /* Allocate space and encode */

                sz = PyObjCRT_SizeOfType(argtype);
                if (sz == -1) {
                    return -1;
                }
                byref[i] = PyMem_Malloc(sz);
                if (unlikely(byref[i] == NULL)) { // LCOV_BR_EXCL_LINE
                    // LCOV_EXCL_START
                    PyErr_NoMemory();
                    return -1;
                    // LCOV_EXCL_STOP
                }
                *valueCount = i;
                error       = depythonify_c_value(argtype, argument, byref[i]);
                if (error != -1) {
                    arglist[i] = PyObjCFFI_Typestr2FFI(argtype);
                    if (arglist[i] == NULL) {
                        PyMem_Free(byref[i]);
                        byref[i] = NULL;
                        return -1;
                    }

                    byref_attr[i].token = 0;
                    if (*argtype == _C_ARY_B) { // LCOV_BR_EXCL_LINE
                        values[i] = &byref[i];  // LCOV_EXCL_LINE

                    } else {
                        values[i] = byref[i];
                    }
                }
                break;

            case _C_INOUT:
            case _C_IN:
            case _C_CONST:
                assert(!(argtype[1] == _C_PTR && argtype[2] == _C_VOID
                         && methinfo->argtype[i]->ptrType == PyObjC_kPointerPlain));
                if (argtype[1] == _C_CHARPTR
                    || (argtype[1] == _C_PTR
                        && !PyObjCPointerWrapper_HaveWrapper(argtype + 1))) {
                    /* Allocate space and encode */
                    const char* resttype = argtype + 2;
                    if (argtype[1] == _C_CHARPTR) {
                        resttype = gCharEncoding;
                    } else if (argtype[2] == _C_UNDEF) {
                        /* This better be a function argument, other types of 'undefined'
                         * arguments aren't supported.
                         */
                        if (methinfo->argtype[i]->callable == NULL) {
                            PyErr_SetString(
                                PyExc_ValueError,
                                "calling method/function with 'undefined' argument");
                            return -1;
                        }
                        argbuf_cur =
                            align(argbuf_cur, __alignof__(PyObjC_callback_function));
                        arg = argbuf + argbuf_cur;
                        argbuf_cur += sizeof(PyObjC_callback_function);
                        assert(argbuf_cur <= argbuf_len);
                        arglist[i]  = PyObjCFFI_Typestr2FFI(argtype);
                        values[i]   = arg;
                        *valueCount = i;

                        if (argument == Py_None) {
                            *(PyObjC_callback_function*)arg = NULL;

                        } else {
                            PyObjC_callback_function closure;
                            PyObject*                v =
                                PyObject_GetAttrString(argument, "pyobjc_closure");
                            if (v == NULL) {
                                if (!methinfo->argtype[i]->callableRetained) {
                                    /* The callback isn't retained by the called function,
                                     * therefore we can safely synthesize a closure and
                                     * clean it up after the call.
                                     */
                                    PyErr_Clear();

                                    closure = PyObjCFFI_MakeFunctionClosure(
                                        methinfo->argtype[i]->callable, argument);
                                    if (closure == NULL) {
                                        return -1;
                                    }
                                    byref_attr[i].obj =
                                        PyCapsule_New((void*)closure, "objc.__imp__",
                                                      imp_capsule_cleanup);
                                } else {
                                    PyErr_SetString(
                                        PyExc_TypeError,
                                        "Callable argument is not a PyObjC closure");
                                    return -1;
                                }

                            } else {
                                if (!PyCapsule_CheckExact(v)) {
                                    PyErr_SetString(PyExc_TypeError,
                                                    "Invalid pyobjc_closure attribute");
                                    return -1;
                                }
                                closure = (PyObjC_callback_function)PyCapsule_GetPointer(
                                    v, "objc.__imp__");
                                if (closure == NULL) { // LCOV_BR_EXCL_LINE
                                    // LCOV_EXCL_START
                                    PyErr_SetString(PyExc_TypeError,
                                                    "Invalid pyobjc_closure attribute");
                                    return -1;
                                    // LCOV_EXCL_STOP
                                }
                            }
                            *(PyObjC_callback_function*)arg = closure;
                        }
                        break;
                    }

                    if (argument == PyObjC_NULL || argument == Py_None) {
                        if (methinfo->argtype[i]->allowNULL) {

                            byref[i]    = NULL;
                            error       = 0;
                            *valueCount = i;
                        } else {
                            PyErr_Format(PyExc_ValueError,
                                         "argument %ld isn't allowed to be NULL",
                                         i - argOffset);
                            error = -1;
                        }

                    } else {
                        switch (methinfo->argtype[i]->ptrType) { // LCOV_BR_EXCL_LINE
                        case PyObjC_kPointerPlain:
                            byref[i] = PyMem_Malloc(PyObjCRT_SizeOfType(resttype));
                            if (unlikely(byref[i] == NULL)) { // LCOV_BR_EXCL_LINE
                                // LCOV_EXCL_START
                                PyErr_NoMemory();
                                error = -1;
                                // LCOV_EXCL_STOP
                            } else { // LCOV_EXCL_LINE
                                error = depythonify_c_value(resttype, argument, byref[i]);
                                *valueCount = i;
                            }
                            break;

                        case PyObjC_kFixedLengthArray:
                            count = methinfo->argtype[i]->arrayArg;

                            byref_attr[i].token = PyObjC_PythonToCArray(
                                argtype[0] == _C_INOUT, YES, resttype, argument,
                                byref + i, &count, &byref_attr[i].obj,
                                &byref_attr[i].view);
                            if (byref_attr[i].token == -1) {
                                error = -1;
                            } else {
                                *valueCount = i;
                                error       = 0;
                            }
                            break;

                        case PyObjC_kVariableLengthArray:
                            /* TODO: add explicit support for UniChar arrays */
                            byref_attr[i].token = PyObjC_PythonToCArray(
                                argtype[0] == _C_INOUT, YES, resttype, argument,
                                byref + i, NULL, &byref_attr[i].obj, &byref_attr[i].view);
                            if (byref_attr[i].token == -1) {
                                error = -1;
                            } else {
                                *valueCount = i;
                                error       = 0;
                            }
                            break;

                        case PyObjC_kNullTerminatedArray:
                            if (*resttype == _C_CHAR_AS_TEXT && PyBytes_Check(argument)) {
                                byref[i] = PyMem_Malloc(PyBytes_Size(argument) + 1);
                                if (unlikely(byref[i] == NULL)) { // LCOV_BR_EXCL_LINE
                                    // LCOV_EXCL_START
                                    PyErr_NoMemory();
                                    error = -1;
                                    // LCOV_EXCL_STOP
                                } else { // LCOV_EXCL_LINE
                                    memcpy(byref[i], PyBytes_AsString(argument),
                                           PyBytes_Size(argument));
                                    ((char*)(byref[i]))[PyBytes_Size(argument)] = '\0';
                                    *valueCount                                 = i;
                                }

                            } else if (*resttype == _C_CHAR_AS_TEXT
                                       && PyByteArray_Check(argument)) {
                                byref[i] = PyMem_Malloc(PyByteArray_Size(argument) + 1);
                                if (unlikely(byref[i] == NULL)) { // LCOV_BR_EXCL_LINE
                                    // LCOV_EXCL_START
                                    PyErr_NoMemory();
                                    error = -1;
                                    // LCOV_EXCL_STOP
                                } else { // LCOV_EXCL_LINE
                                    memcpy(byref[i], PyByteArray_AsString(argument),
                                           PyByteArray_Size(argument));
                                    ((char*)(byref[i]))[PyByteArray_Size(argument)] =
                                        '\0';
                                    *valueCount = i;
                                }

                            } else if (*resttype == _C_UNICHAR
                                       && PyUnicode_Check(argument)) {
                                PyObject* as_utf16 = PyUnicode_AsUTF16String(argument);
                                if (as_utf16 == NULL) {
                                    error = -1;
                                } else {
                                    byref[i] = PyMem_Malloc(PyBytes_Size(as_utf16));
                                    if (unlikely(byref[i] == NULL)) { // LCOV_BR_EXCL_LINE
                                        // LCOV_EXCL_START
                                        Py_CLEAR(as_utf16);
                                        PyErr_NoMemory();
                                        error = -1;
                                        // LCOV_EXCL_STOP
                                    } else { // LCOV_EXCL_LINE
                                        memcpy(byref[i], PyBytes_AsString(as_utf16) + 2,
                                               PyBytes_Size(as_utf16) - 2);
                                        *(unichar*)(((char*)byref[i])
                                                    + PyBytes_Size(as_utf16) - 2) = 0;
                                        Py_CLEAR(as_utf16);
                                        *valueCount = i;
                                    }
                                }

                            } else {
                                seq   = NULL;
                                count = c_array_nullterminated_size(argument, &seq);
                                if (seq == NULL) {
                                    error = -1;
                                } else {
                                    byref[i] = PyMem_Malloc(
                                        count * PyObjCRT_SizeOfType(resttype));
                                    if (unlikely(byref[i] == NULL)) { // LCOV_BR_EXCL_LINE
                                        // LCOV_EXCL_START
                                        PyErr_NoMemory();
                                        error = -1;
                                        // LCOV_EXCL_STOP
                                    } else { // LCOV_EXCL_LINE
                                        error = depythonify_c_array_nullterminated(
                                            resttype, count, seq, byref[i],
                                            methinfo->argtype[i]->alreadyRetained,
                                            methinfo->argtype[i]->alreadyCFRetained);
                                    }
                                    Py_DECREF(seq);
                                    *valueCount = i;
                                }
                            }
                            break;

                        case PyObjC_kArrayCountInArg:
                            have_counted_array = YES;
                            error              = 0;
                            break;

                        case PyObjC_kDerefResultPointer:
                            PyErr_SetString(
                                PyObjCExc_Error,
                                "using 'deref_result_pointer' metadata for an argument");
                            error = -1;
                            break;

                        default:
                            // LCOV_EXCL_START
                            PyErr_Format(PyExc_SystemError, "Unhandled pointer type: %d",
                                         methinfo->argtype[i]->ptrType);
                            error = -1;
                            // LCOV_EXCL_STOP
                        } // LCOV_EXCL_LINE
                    }

                    arglist[i]  = &ffi_type_pointer;
                    values[i]   = byref + i;
                    *valueCount = i;

                } else {
                    /* just encode */
                    argbuf_cur = align(argbuf_cur, PyObjCRT_AlignOfType(argtype + 1));
                    arg        = argbuf + argbuf_cur;
                    argbuf_cur += PyObjCRT_SizeOfType(argtype + 1);
                    assert(argbuf_cur <= argbuf_len);

                    if (methinfo->argtype[i]->printfFormat) {
                        printf_format = argument;
                        Py_INCREF(argument);
                    }
                    error = depythonify_c_value(argtype + 1, argument, arg);

                    arglist[i]  = PyObjCFFI_Typestr2FFI(argtype + 1);
                    values[i]   = arg;
                    *valueCount = i;
                }
                break;

            case _C_CHARPTR:

                arglist[i] = NULL;
                if (argument == PyObjC_NULL) {
                    if (methinfo->argtype[i]->allowNULL) {
                        byref[i]    = NULL;
                        error       = 0;
                        *valueCount = i;

                    } else {
                        PyErr_Format(PyExc_ValueError,
                                     "argument %ld isn't allowed to be NULL",
                                     i - argOffset);
                        error = -1;
                    }

                } else {
                    switch (methinfo->argtype[i]->ptrType) {
                    case PyObjC_kPointerPlain:
                        argbuf_cur = align(argbuf_cur, PyObjCRT_AlignOfType(argtype));
                        arg        = argbuf + argbuf_cur;
                        argbuf_cur += PyObjCRT_SizeOfType(argtype);
                        assert(argbuf_cur <= argbuf_len);

                        if (methinfo->argtype[i]->printfFormat) {
                            printf_format = argument;
                            Py_INCREF(argument);
                        }

                        error = depythonify_c_value(argtype, argument, arg);

                        arglist[i]  = PyObjCFFI_Typestr2FFI(argtype);
                        values[i]   = arg;
                        *valueCount = i;
                        break;

                    case PyObjC_kFixedLengthArray: {
                        char resttype[]     = {_C_CHR, 0};
                        count               = methinfo->argtype[i]->arrayArg;
                        byref_attr[i].token = PyObjC_PythonToCArray(
                            NO, YES, resttype, argument, byref + i, &count,
                            &byref_attr[i].obj, &byref_attr[i].view);

                        *valueCount = i;
                        if (byref_attr[i].token == -1) {
                            error = -1;
                        }
                    } break;

                    case PyObjC_kVariableLengthArray: {
                        Py_buffer view;

                        error = PyObject_GetBuffer(argument, &view, PyBUF_CONTIG_RO);
                        if (error != -1) {
                            byref[i] = PyMem_Malloc(view.len);

                            if (unlikely(byref[i] == NULL)) { // LCOV_BR_EXCL_LINE
                                // LCOV_EXCL_START
                                PyErr_NoMemory();
                                error = -1;
                                // LCOV_EXCL_STOP

                            } else {
                                memcpy(byref[i], view.buf, view.len);
                                *valueCount = i;
                                error       = 0;
                            }

                            PyBuffer_Release(&view);
                        }
                    }

                    break;

                    case PyObjC_kNullTerminatedArray: {
                        Py_buffer view;

                        error = PyObject_GetBuffer(argument, &view, PyBUF_CONTIG_RO);
                        if (error != -1) {
                            byref[i] = PyMem_Malloc(view.len + 1);

                            if (byref[i] == NULL) { // LCOV_BR_EXLC_LINE
                                // LCOV_EXCL_START
                                PyErr_NoMemory();
                                error = -1;
                                // LCOV_EXCL_STOP

                            } else {
                                memcpy(byref[i], view.buf, view.len);
                                ((char*)byref[i])[view.len] = '\0';
                                *valueCount                 = i;
                            }

                            PyBuffer_Release(&view);
                        }
                    } break;

                    case PyObjC_kArrayCountInArg:
                        have_counted_array = YES;
                        error              = 0;
                        break;

                    case PyObjC_kDerefResultPointer:
                        PyErr_SetString(
                            PyObjCExc_Error,
                            "using 'deref_result_pointer' metadata for an argument");
                        error = -1;
                        break;
                    }
                }

                if (arglist[i] == NULL) {
                    arglist[i]  = &ffi_type_pointer;
                    values[i]   = byref + i;
                    *valueCount = i;
                }
                break;

            case _C_PTR:
                if (argtype[1] == _C_UNDEF) {
                    /* This better be a function argument, other types of 'undefined'
                     * arguments aren't supported.
                     */
                    if (methinfo->argtype[i]->callable == NULL) {
                        PyErr_SetString(
                            PyExc_ValueError,
                            "calling method/function with 'undefined' argument");
                        return -1;
                    }

                    argbuf_cur = align(argbuf_cur, __alignof__(PyObjC_callback_function));
                    arg        = argbuf + argbuf_cur;
                    argbuf_cur += sizeof(PyObjC_callback_function);
                    assert(argbuf_cur <= argbuf_len);
                    arglist[i]  = PyObjCFFI_Typestr2FFI(argtype);
                    values[i]   = arg;
                    *valueCount = i;

                    if (argument == Py_None) {
                        *(PyObjC_callback_function*)arg = NULL;

                    } else {
                        PyObjC_callback_function closure;
                        PyObject* v = PyObject_GetAttrString(argument, "pyobjc_closure");
                        if (v == NULL) {
                            if (!methinfo->argtype[i]->callableRetained) {
                                /* The callback isn't retained by the called function,
                                 * therefore we can safely synthesize a closure and
                                 * clean it up after the call.
                                 */
                                PyErr_Clear();

                                closure = PyObjCFFI_MakeFunctionClosure(
                                    methinfo->argtype[i]->callable, argument);
                                if (closure == NULL) {
                                    return -1;
                                }

                                byref_attr[i].obj = PyCapsule_New(
                                    (void*)closure, "objc.__imp__", imp_capsule_cleanup);

                            } else {
                                PyErr_SetString(
                                    PyExc_TypeError,
                                    "Callable argument is not a PyObjC closure");
                                return -1;
                            }

                        } else {
                            if (!PyCapsule_CheckExact(v)) {
                                PyErr_SetString(PyExc_TypeError,
                                                "Invalid pyobjc_closure attribute");
                                return -1;
                            }

                            closure = (PyObjC_callback_function)PyCapsule_GetPointer(
                                v, "objc.__imp__");
                            if (closure == NULL) { // LCOV_BR_EXCL_LINE
                                /* Can only get here due to bug in this extension */
                                // LCOV_EXCL_START
                                PyErr_SetString(PyExc_TypeError,
                                                "Invalid pyobjc_closure attribute");
                                return -1;
                                // LCOV_EXCL_STOP
                            }
                        }
                        *(PyObjC_callback_function*)arg = closure;
                    }
                    break;
                } else {
                    /* FALL THROUGH */
                }

            case _C_ID:
                if (argtype[0] == _C_ID && argtype[1] == '?') {
                    /* Argument is a block */
                    if (argument == Py_None) {
                        argbuf_cur = align(argbuf_cur, PyObjCRT_AlignOfType(argtype));
                        arg        = argbuf + argbuf_cur;
                        argbuf_cur += PyObjCRT_SizeOfType(argtype);
                        assert(argbuf_cur <= argbuf_len);
                        *(void**)arg = NULL;
                        *valueCount  = i;
                    } else {
                        if (methinfo->argtype[i]->callable == NULL) {
                            PyErr_Format(
                                PyExc_TypeError,
                                "Argument %ld is a block, but no signature available", i);
                            return -1;
                        }
                        argbuf_cur = align(argbuf_cur, PyObjCRT_AlignOfType(argtype));
                        arg        = argbuf + argbuf_cur;
                        argbuf_cur += PyObjCRT_SizeOfType(argtype);
                        assert(argbuf_cur <= argbuf_len);
                        assert(methinfo->argtype[i]->callable != NULL);
                        *(void**)arg =
                            PyObjCBlock_Create(methinfo->argtype[i]->callable, argument);
                        if (*(void**)arg == NULL) {
                            return -1;
                        }
                        byref_attr[i].obj = PyCapsule_New(*(void**)arg, "objc.__block__",
                                                          block_capsule_cleanup);
                    }
                    arglist[i]  = PyObjCFFI_Typestr2FFI(argtype);
                    values[i]   = arg;
                    *valueCount = i;

                    break;
                }
                /* else: fallthrough */

            default:
                argbuf_cur = align(argbuf_cur, PyObjCRT_AlignOfType(argtype));
                arg        = argbuf + argbuf_cur;
                argbuf_cur += PyObjCRT_SizeOfType(argtype);
                assert(argbuf_cur <= argbuf_len);

                if (methinfo->argtype[i]->printfFormat) {
                    printf_format = argument;
                    Py_INCREF(argument);
                }

                error = depythonify_c_value(argtype, argument, arg);

                arglist[i]  = PyObjCFFI_Typestr2FFI(argtype);
                *valueCount = i;
                if (arglist[i] == NULL) {
                    return -1;
                }
                values[i] = arg;
            }

            if (error == -1) {
                return -1;
            }
            py_arg++;
        }
    }

    if (have_counted_array) {
        py_arg = 0;

        for (i = argOffset; i < meth_arg_count; i++) {
            PyObject*   argument = NULL;
            const char* argtype  = methinfo->argtype[i]->type;
            assert(argtype != NULL);

            if (argtype[0] == _C_OUT
                && (argtype[1] == _C_PTR || argtype[1] == _C_CHARPTR)) {
                argument = args[py_arg];
                py_arg++;

                const char* resttype = argtype + 2;
                if (argtype[1] == _C_CHARPTR) {
                    resttype = gCharEncoding;
                }

                if (methinfo->argtype[i]->ptrType == PyObjC_kArrayCountInArg) {
                    if (methinfo->argtype[i]->arrayArg < 0
                        || methinfo->argtype[i]->arrayArg >= Py_SIZE(methinfo)) {
                        PyErr_SetString(PyObjCExc_Error,
                                        "array size in invalid argument");
                        return -1;
                    }
                    count = extract_count(
                        methinfo->argtype[i]->arrayArg - (int)argOffset,
                        methinfo->argtype[methinfo->argtype[i]->arrayArg]->type,
                        values[methinfo->argtype[i]->arrayArg]);

                    if (count == -1 && PyErr_Occurred()) {
                        return -1;
                    }

                    if (argument && PyObject_CheckBuffer(argument)) {
                        byref_attr[i].token = PyObjC_PythonToCArray(
                            YES, YES, resttype, argument, byref + i, &count,
                            &byref_attr[i].obj, &byref_attr[i].view);
                        if (byref_attr[i].token == -1) {
                            return -1;
                        }

                    } else if (argument == PyObjC_NULL) {
                        byref[i] = NULL;
                    } else {
                        PyErr_Clear();

                        if (byref[i] != NULL) {
                            PyMem_Free(byref[i]);
                            byref[i] = NULL;
                        }

                        byref[i] = PyMem_Malloc(count * PyObjCRT_SizeOfType(resttype));
                        if (unlikely(byref[i] == NULL)) { // LCOV_BR_EXCL_LINE
                            // LCOV_EXCL_START
                            PyErr_NoMemory();
                            return -1;
                            // LCOV_EXCL_STOP
                        } else {
                            memset(byref[i], 0, count * PyObjCRT_SizeOfType(resttype));
                        }
                    }
                }

                arglist[i]  = &ffi_type_pointer;
                values[i]   = byref + i;
                *valueCount = MAX(*valueCount, i);

            } else {
                /* Encode argument, maybe after allocating space */
                if (argtype[0] == _C_OUT) // LCOV_BR_EXCL_LINE
                    /* XXX: this cannot happen, remove block after fully verifying */
                    argtype++; // LCOV_EXCL_LINE

                argument = args[py_arg];
                py_arg++;

                switch (*argtype) {
                case _C_CHARPTR:
                case _C_INOUT:
                case _C_IN:
                case _C_CONST:
                    if (argtype[0] == _C_CHARPTR || argtype[1] == _C_PTR
                        || argtype[1] == _C_CHARPTR) {
                        /* Allocate space and encode */
                        const char* resttype = argtype + 2;
                        if (argtype[0] == _C_CHARPTR || argtype[1] == _C_CHARPTR) {
                            resttype = gCharEncoding;
                        }

                        if (argument != PyObjC_NULL) {
                            switch (methinfo->argtype[i]->ptrType) {
                            case PyObjC_kPointerPlain:
                            case PyObjC_kNullTerminatedArray:
                            case PyObjC_kFixedLengthArray:
                            case PyObjC_kVariableLengthArray:
                            case PyObjC_kDerefResultPointer:
                                /* To keep the compiler happy */
                                break;

                            case PyObjC_kArrayCountInArg:
                                if (methinfo->argtype[i]->arrayArg < 0
                                    || methinfo->argtype[i]->arrayArg
                                           >= Py_SIZE(methinfo)) {
                                    PyErr_SetString(PyObjCExc_Error,
                                                    "array size in invalid argument");
                                    return -1;
                                }
                                if (byref[i] != NULL)
                                    abort();
                                count = extract_count(
                                    methinfo->argtype[i]->arrayArg - (int)argOffset,
                                    methinfo->argtype[methinfo->argtype[i]->arrayArg]
                                        ->type,
                                    values[methinfo->argtype[i]->arrayArg]);
                                if (count == -1 && PyErr_Occurred()) {
                                    return -1;
                                }

                                byref_attr[i].token = PyObjC_PythonToCArray(
                                    argtype[0] == _C_INOUT, NO, resttype, argument,
                                    byref + i, &count, &byref_attr[i].obj,
                                    &byref_attr[i].view);
                                if (byref_attr[i].token == -1) {
                                    return -1;
                                }

                                arglist[i]  = &ffi_type_pointer;
                                values[i]   = byref + i;
                                *valueCount = MAX(*valueCount, i);
                                break;
                            }
                        }
                    }
                    break;
                }
            }
        }
    }

    if (methinfo->variadic && printf_format) {
        Py_ssize_t r;

        r = parse_printf_args(printf_format, args, nargs, py_arg, byref, byref_attr,
                              arglist, values, Py_SIZE(methinfo), valueCount);
        if (r == -1) {
            return -1;
        }

        Py_DECREF(printf_format);
        printf_format = NULL;

        return r;

    } else if (methinfo->variadic && methinfo->null_terminated_array) {
        Py_ssize_t r;

        r = parse_varargs_array(methinfo, args, nargs, py_arg, byref, arglist, values, -1,
                                valueCount);

        if (r == -1) {
            return -1;
        }

        return r;

    } else if (methinfo->variadic && methinfo->arrayArg != -1) {
        Py_ssize_t r;
        if (methinfo->arrayArg < 0 || methinfo->arrayArg >= Py_SIZE(methinfo)) {
            PyErr_SetString(PyObjCExc_Error, "array size in invalid argument");
            return -1;
        }
        Py_ssize_t cnt = extract_count(methinfo->arrayArg - (int)argOffset,
                                       methinfo->argtype[methinfo->arrayArg]->type,
                                       values[methinfo->arrayArg]);

        if (cnt == -1) {
            return -1;
        }

        r = parse_varargs_array(methinfo, args, nargs, py_arg, byref, arglist, values,
                                cnt, valueCount);

        if (r == -1) {
            return -1;
        }
        return r;
    }

    return Py_SIZE(methinfo);
}

Py_ssize_t
PyObjCFFI_ParseArguments_Simple(
    PyObjCMethodSignature* methinfo, Py_ssize_t argOffset, PyObject* const* args,
    size_t     nargs __attribute__((__unused__)), /* Only used in debug builds */
    Py_ssize_t argbuf_cur, unsigned char* argbuf,
    Py_ssize_t argbuf_len __attribute__((__unused__)), /* only used in debug builds */
    void**     values)
/*
 * A variant of ParseArguments for "simple" functions (see method-signature.m for the
 * definition
 */
{
    void*      arg;
    Py_ssize_t meth_arg_count = Py_SIZE(methinfo);

    assert(methinfo->shortcut_signature);
    assert(meth_arg_count - argOffset <= (Py_ssize_t)nargs);

    for (Py_ssize_t i = argOffset, py_arg = 0; i < meth_arg_count; i++, py_arg++) {

        const char* argtype = methinfo->argtype[i]->type;
        assert(argtype != NULL);
        PyObject* argument = args[py_arg];
        argbuf_cur         = align(argbuf_cur, PyObjCRT_AlignOfType(argtype));
        arg = values[i] = argbuf + argbuf_cur;
        argbuf_cur += PyObjCRT_SizeOfType(argtype);
        assert(argbuf_cur <= argbuf_len);

        int error = depythonify_c_value(argtype, argument, arg);
        if (error == -1) {
            return -1;
        }
    }

    return 0;
}

PyObject* _Nullable PyObjCFFI_BuildResult(PyObjCMethodSignature* methinfo,
                                          Py_ssize_t argOffset, void* pRetval,
                                          void** byref, struct byref_attr* byref_attr,
                                          Py_ssize_t byref_out_count, void** argvalues)
{
    PyObject*  result      = NULL;
    PyObject*  objc_result = NULL;
    int        py_arg;
    void*      arg;
    Py_ssize_t i;
    Py_ssize_t count;

    if ((*methinfo->rettype->type != _C_VOID) /* && (![methinfo isOneway]) */) {
        const char* tp = methinfo->rettype->type;

        tp = PyObjCRT_SkipTypeQualifiers(tp);
        if (unlikely(tp == NULL)) { // LCOV_BR_EXCL_LINE
            return NULL;            // LCOV_EXCL_LINE
        }

        /* Pointer values: */
        if (tp[0] == _C_PTR && tp[1] == _C_UNDEF && methinfo->rettype->callable) {
            if (*(void**)pRetval == NULL) {
                objc_result = Py_None;
                Py_INCREF(Py_None);

            } else {
                objc_result = PyObjCFunc_WithMethodSignature(NULL, *(void**)pRetval,
                                                             methinfo->rettype->callable);
                if (objc_result == NULL) {
                    return NULL;
                }
            }

        } else if (*tp == _C_CHARPTR
                   || (*tp == _C_PTR && !PyObjCPointerWrapper_HaveWrapper(tp))) {
            const char* resttype = tp + 1;

            if (*tp == _C_CHARPTR) {
                resttype = gCharEncoding;
            }

            switch (methinfo->rettype->ptrType) { // LCOV_BR_EXCL_LINE
            case PyObjC_kPointerPlain:
                /* 'Fall through' to default behaviour */
                break;

            case PyObjC_kNullTerminatedArray:
                if (*(void**)pRetval == NULL) {
                    Py_INCREF(PyObjC_NULL);
                    objc_result = PyObjC_NULL;
                } else {
                    objc_result = pythonify_c_array_nullterminated(
                        resttype, *(void**)pRetval, methinfo->rettype->alreadyRetained,
                        methinfo->rettype->alreadyCFRetained);
                    if (objc_result == NULL) {
                        return NULL;
                    }
                }
                break;

            case PyObjC_kFixedLengthArray:
                if (*(void**)pRetval == NULL) {
                    Py_INCREF(PyObjC_NULL);
                    objc_result = PyObjC_NULL;

                } else {
                    objc_result = PyObjC_CArrayToPython2(
                        resttype, *(void**)pRetval, methinfo->rettype->arrayArg,
                        methinfo->rettype->alreadyRetained,
                        methinfo->rettype->alreadyCFRetained);
                    if (objc_result == NULL) {
                        return NULL;
                    }
                }
                break;

            case PyObjC_kVariableLengthArray:
                /* FIXME: explicit support for UniChar buffers */
                if (*(void**)pRetval == NULL) {
                    Py_INCREF(PyObjC_NULL);
                    objc_result = PyObjC_NULL;

                } else {
                    objc_result = PyObjCVarList_New(resttype, *(void**)pRetval);
                }
                break;

            case PyObjC_kArrayCountInArg:

                if (*(void**)pRetval == NULL) {
                    Py_INCREF(PyObjC_NULL);
                    objc_result = PyObjC_NULL;

                } else {
                    if (methinfo->rettype->arrayArg < 0
                        || methinfo->rettype->arrayArg >= Py_SIZE(methinfo)) {
                        PyErr_SetString(PyObjCExc_Error,
                                        "array size in invalid argument");
                        return NULL;
                    }
                    count = extract_count(
                        methinfo->rettype->arrayArg - (int)argOffset,
                        methinfo->argtype[methinfo->rettype->arrayArg]->type,
                        argvalues[methinfo->rettype->arrayArg]);

                    if (count == -1 && PyErr_Occurred()) {
                        return NULL;
                    }

                    objc_result =
                        PyObjC_CArrayToPython2(resttype, *(void**)pRetval, count,
                                               methinfo->rettype->alreadyRetained,
                                               methinfo->rettype->alreadyCFRetained);

                    if (objc_result == NULL) {
                        return NULL;
                    }
                }
                break;

            case PyObjC_kDerefResultPointer:
                if (*(void**)pRetval == NULL) {
                    Py_INCREF(PyObjC_NULL);
                    objc_result = PyObjC_NULL;
                } else {
                    objc_result = pythonify_c_value(tp + 1, *(void**)pRetval);
                    if (objc_result == NULL) {
                        return NULL;
                    }
                }

                break;

            default:
                // LCOV_EXCL_START
                PyErr_Format(PyExc_SystemError, "Unhandled pointer type: %d",
                             methinfo->rettype->ptrType);
                return NULL;
                // LCOV_EXCL_STOP
            }

            if (methinfo->free_result) {
                free(*(void**)pRetval);
            }
        }

        /* default behaviour: */
        if (objc_result == NULL) {
            if (tp[0] == _C_ID && tp[1] == '?') {
                /* The value is a block, those values are
                 * treated slightly differently than normal:
                 * - always use -copy on them to ensure we
                 *   can safely store them.
                 * - try to attach the calling signature to the
                 *   block.
                 */
                id v        = [*(id*)pRetval copy];
                objc_result = pythonify_c_return_value(tp, &v);
                [v release];
                if (unlikely(objc_result == NULL)) { // LCOV_BR_EXCL_LINE
                    return NULL;                     // LCOV_EXCL_LINE
                }

                if (PyObjCObject_Check(objc_result)
                    && PyObjCObject_IsBlock(objc_result)) {
                    PyObjCMethodSignature* block_methinfo =
                        PyObjCObject_GetBlockSignature(objc_result);
                    if (block_methinfo == NULL) {
                        /* Result is an (Objective-)C block for which we don't have a
                         * Python signature
                         *
                         * 1) Try to extract from the metadata system
                         * 2) Try to extract from the ObjC runtime
                         *
                         * Both systems may not have the required information.
                         */
                        if (methinfo->rettype->callable != NULL) {
                            PyObjCMethodSignature* tmp = PyObjCObject_SetBlockSignature(
                                objc_result, methinfo->rettype->callable);
                            assert(tmp != NULL);
                            Py_CLEAR(tmp);
                        } else {
                            const char* signature = PyObjCBlock_GetSignature(v);
                            if (signature != NULL) {
                                PyObjCMethodSignature* sig =
                                    PyObjCMethodSignature_WithMetaData(signature, NULL,
                                                                       YES);

                                if (sig == NULL) { // LCOV_BR_EXCL_LINE
                                    // LCOV_EXCL_START
                                    Py_DECREF(objc_result);
                                    return NULL;
                                    // LCOV_EXCL_STOP
                                }
                                PyObjCMethodSignature* tmp =
                                    PyObjCObject_SetBlockSignature(objc_result, sig);
                                assert(tmp != NULL);
                                Py_CLEAR(tmp);
                                Py_CLEAR(sig);
                            }
                        }
                    } else {
                        Py_DECREF(block_methinfo);
                    }
                }
            } else {

                objc_result = pythonify_c_return_value(tp, pRetval);
                if (objc_result == NULL) {
                    return NULL;
                }
            }

            if (methinfo->rettype->alreadyRetained) {
                if (PyObjCObject_Check(objc_result)) {
                    /* pythonify_c_return_value has retained the object, but we already
                     * own a reference, therefore give the ref away again
                     */
                    [PyObjCObject_GetObject(objc_result) release];
                }
            } else if (methinfo->rettype->alreadyCFRetained) {
                if (PyObjCObject_Check(objc_result)) {
                    /* pythonify_c_return_value has retained the object, but we already
                     * own a reference, therefore give the ref away again
                     */
                    CFRelease(PyObjCObject_GetObject(objc_result));
                }
            }
        }
    } else {
        Py_INCREF(Py_None);
        objc_result = Py_None;
    }

    if (byref_out_count == 0) {
        return objc_result;

    } else {
        assert(byref_out_count > 0);

        if (*methinfo->rettype->type == _C_VOID) {
            if (byref_out_count > 1) {
                result = PyTuple_New(byref_out_count);
                if (unlikely(result == NULL)) { // LCOV_BR_EXCL_LINE
                    return NULL;                // LCOV_EXCL_LINE
                }
            } else {
                result = NULL;
            }
            Py_DECREF(objc_result);
            py_arg = 0;

        } else {
            result = PyTuple_New(byref_out_count + 1);
            if (unlikely(result == NULL)) { // LCOV_BR_EXCL_LINE
                return NULL;                // LCOV_EXCL_LINE
            }
            PyTuple_SET_ITEM(result, 0, objc_result);
            py_arg = 1;
        }

        objc_result = NULL;

        for (i = argOffset; i < Py_SIZE(methinfo); i++) {
            const char* argtype = methinfo->argtype[i]->type;
            assert(argtype != NULL);
            PyObject* v = NULL;

            switch (*argtype) {
            case _C_INOUT:
            case _C_OUT:
                if (argtype[1] == _C_CHARPTR
                    || (argtype[1] == _C_PTR
                        && !PyObjCPointerWrapper_HaveWrapper(argtype + 1))) {
                    const char* resttype = argtype + 2;
                    if (argtype[1] == _C_CHARPTR) {
                        resttype = gCharEncoding;
                    }

                    arg = byref[i];

                    if (arg == NULL) {
                        v = PyObjC_NULL;
                        Py_INCREF(v);

                    } else if (byref_attr[i].obj != NULL) {
                        v = byref_attr[i].obj;
                        Py_INCREF(v);

                    } else {
                        switch (methinfo->argtype[i]->ptrType) {
                        case PyObjC_kPointerPlain:

                            if (resttype[0] == _C_ID && resttype[1] == '?') {
                                id tmp = [*(id*)arg copy];
                                v      = pythonify_c_value(resttype, &tmp);
                                [tmp release];

                                if (v != NULL && methinfo->argtype[i]->callable != NULL) {
                                    if (PyObjCObject_Check(v)
                                        && PyObjCObject_IsBlock(v)) {
                                        PyObjCMethodSignature* tmpinfo =
                                            PyObjCObject_GetBlockSignature(v);
                                        if (tmpinfo == NULL) {
                                            assert(methinfo->argtype != NULL);
                                            PyObjCMethodSignature* tmp =
                                                PyObjCObject_SetBlockSignature(
                                                    v, methinfo->argtype[i]->callable);
                                            assert(tmp != NULL);
                                            Py_CLEAR(tmp);
                                        }
                                        Py_CLEAR(tmpinfo);
                                    }
                                }
                            } else {
                                v = pythonify_c_value(resttype, arg);
                            }
                            if (v == NULL) {
                                goto error_cleanup;
                            }
                            if (methinfo->argtype[i]->alreadyRetained
                                && PyObjCObject_Check(v)) {
                                [PyObjCObject_GetObject(v) release];
                            }
                            if (methinfo->argtype[i]->alreadyCFRetained
                                && PyObjCObject_Check(v)) {
                                CFRelease(PyObjCObject_GetObject(v));
                            }
                            break;

                        case PyObjC_kFixedLengthArray:
                            if (methinfo->argtype[i]->arraySizeInRetval) {
                                count =
                                    extract_count(-1, methinfo->rettype->type, pRetval);
                                if (count == -1 && PyErr_Occurred())
                                    goto error_cleanup;

                            } else {
                                count = methinfo->argtype[i]->arrayArg;
                            }

                            if (*resttype == _C_UNICHAR) {

                                int byteorder = 0;
                                v = PyUnicode_DecodeUTF16(arg, count * 2, NULL,
                                                          &byteorder);
                                if (!v)
                                    goto error_cleanup;

                            } else {
                                v = PyObjC_CArrayToPython2(
                                    resttype, arg, count,
                                    methinfo->argtype[i]->alreadyRetained,
                                    methinfo->argtype[i]->alreadyCFRetained);
                                if (!v)
                                    goto error_cleanup;
                            }
                            break;

                        case PyObjC_kVariableLengthArray:
                            /* 'out/inout' variable length buffers require passing in a
                             * buffer of the correct size, which means we never get here
                             */
                            // LCOV_EXCL_START
                            // assert(0);
                            PyErr_SetString(PyObjCExc_InternalError,
                                            "variable length out without buffer");
                            goto error_cleanup;
                            // LCOV_EXCL_STOP

                        case PyObjC_kNullTerminatedArray:
                            v = pythonify_c_array_nullterminated(
                                resttype, arg, methinfo->argtype[i]->alreadyRetained,
                                methinfo->argtype[i]->alreadyCFRetained);
                            if (!v)
                                goto error_cleanup;
                            break;

                        case PyObjC_kArrayCountInArg:
                            if (methinfo->argtype[i]->arraySizeInRetval) {
                                count =
                                    extract_count(-1, methinfo->rettype->type, pRetval);

                            } else {
                                if (methinfo->argtype[i]->arrayArgOut < 0
                                    || methinfo->argtype[i]->arrayArgOut
                                           >= Py_SIZE(methinfo)) {
                                    PyErr_SetString(PyObjCExc_Error,
                                                    "array size in invalid argument");
                                    goto error_cleanup;
                                }
                                count = extract_count(
                                    methinfo->argtype[i]->arrayArgOut - (int)argOffset,
                                    methinfo->argtype[methinfo->argtype[i]->arrayArgOut]
                                        ->type,
                                    argvalues[methinfo->argtype[i]->arrayArgOut]);
                            }
                            if (count == -1 && PyErr_Occurred())
                                goto error_cleanup;

                            if (*resttype == _C_UNICHAR) {
                                int byteorder = 0;
                                v = PyUnicode_DecodeUTF16(arg, count * 2, NULL,
                                                          &byteorder);
                                if (v == NULL)
                                    goto error_cleanup;

                            } else {
                                v = PyObjC_CArrayToPython2(
                                    resttype, arg, count,
                                    methinfo->argtype[i]->alreadyRetained,
                                    methinfo->argtype[i]->alreadyCFRetained);
                                if (v == NULL)
                                    goto error_cleanup;
                            }

                            break;
                        case PyObjC_kDerefResultPointer:
                            /* Cannot get here, ParseArgs already raised an exception */
                            // LCOV_EXCL_START
                            PyErr_SetString(
                                PyObjCExc_Error,
                                "'deref_result_pointer' for an argument value");
                            goto error_cleanup;
                            // LCOV_EXCL_STOP
                        }
                    }

                    if (result != NULL) {
                        if (unlikely(PyTuple_SetItem(result, py_arg++, v)
                                     < 0)) { // LCOV_BR_EXCL_LINE
                            /* XXX: Recheck the code and replace with
                             *      PyTuple_SET_ITEM + assertion.
                             */
                            // LCOV_EXCL_START
                            Py_DECREF(v);
                            goto error_cleanup;
                            // LCOV_EXCL_STOP
                        }
                    } else {
                        result = v;
                    }
                } else {
                    /* This can only happen with bad metadata,
                     * for example when a CoreFoundation type argument
                     * has been marked as an _C_OUT argument.
                     *
                     * Set the tuple item to None to at least get
                     * a valid tuple at the end (otherwise we'll end
                     * up with a tuple where once of the entries
                     * is a C NULL pointer)
                     *
                     * XXX: I'm pretty sure this cannot happen at all,
                     *      needs further validation.
                     */
                    // LCOV_EXCL_START
                    if (result != NULL) {
                        PyTuple_SET_ITEM(result, py_arg++, Py_None);
                        Py_INCREF(Py_None);
                    }
                    // LCOV_EXCL_STOP
                }
                break;
            }
        }
        return result;
    }

error_cleanup:
    Py_XDECREF(result);
    return NULL;
}

PyObject* _Nullable PyObjCFFI_BuildResult_Simple(PyObjCMethodSignature* methinfo,
                                                 void*                  pRetval)
/*
 * A variant of ParseArguments for "simple" functions (see method-signature.m for the
 * definition
 */
{
    PyObject* objc_result = NULL;

    assert(methinfo->shortcut_signature);

    if ((*methinfo->rettype->type != _C_VOID)) {
        const char* tp = methinfo->rettype->type;

        if (unlikely(tp[0] == _C_ID && tp[1] == '?')) {
            /* The value is a block, those values are
             * treated slightly differently than normal:
             * - always use -copy on them to ensure we
             *   can safely store them.
             * - try to attach the calling signature to the
             *   block.
             */
            id v        = [*(id*)pRetval copy];
            objc_result = pythonify_c_return_value(tp, &v);
            [v release];
            if (objc_result == NULL) { // LCOV_BR_EXCL_LINE
                /* Can only fail due to resource exhaustion */
                return NULL; // LCOV_EXCL_LINE
            }

            if (PyObjCObject_Check(objc_result) && PyObjCObject_IsBlock(objc_result)) {
                PyObjCMethodSignature* block_methinfo =
                    PyObjCObject_GetBlockSignature(objc_result);
                if (block_methinfo == NULL) {
                    /* Result is an (Objective-)C block for which we don't have a Python
                     * signature
                     *
                     * 1) Try to extract from the metadata system
                     * 2) Try to extract from the ObjC runtime
                     *
                     * Both systems may not have the required information.
                     *
                     * XXX: Move to separate function!
                     */

                    if (methinfo->rettype->callable != NULL) {
                        PyObjCMethodSignature* tmp = PyObjCObject_SetBlockSignature(
                            objc_result, methinfo->rettype->callable);
                        assert(tmp != NULL);
                        Py_CLEAR(tmp);
                    } else {
                        const char* signature =
                            PyObjCBlock_GetSignature(PyObjCObject_OBJECT(objc_result));
                        if (signature != NULL) { // LCOV_BR_EXCL_LINE
                            // LCOV_EXCL_START
                            PyObjCMethodSignature* sig =
                                PyObjCMethodSignature_WithMetaData(signature, NULL, YES);

                            if (sig == NULL) {
                                Py_DECREF(objc_result);
                                return NULL;
                            }
                            PyObjCMethodSignature* tmp =
                                PyObjCObject_SetBlockSignature(objc_result, sig);
                            assert(tmp != NULL);
                            Py_CLEAR(tmp);
                            Py_CLEAR(sig);
                        }
                        // LCOV_EXCL_STOP
                    }
                } else {
                    Py_DECREF(block_methinfo);
                }
            }
        } else {

            objc_result = pythonify_c_return_value(tp, pRetval);
            if (objc_result == NULL) {
                return NULL;
            }
        }

        if (unlikely(methinfo->rettype->alreadyRetained)) {
            if (PyObjCObject_Check(objc_result)) {
                /* pythonify_c_return_value has retained the object, but we already
                 * own a reference, therefore give the ref away again
                 */
                [PyObjCObject_GetObject(objc_result) release];
            }
        } else if (unlikely(methinfo->rettype->alreadyCFRetained)) {
            if (PyObjCObject_Check(objc_result)) {
                /* pythonify_c_return_value has retained the object, but we already
                 * own a reference, therefore give the ref away again
                 */
                CFRelease(PyObjCObject_GetObject(objc_result));
            }
        }
    } else {
        Py_INCREF(Py_None);
        objc_result = Py_None;
    }

    return objc_result;
}

void
PyObjCFFI_FreeByRef(Py_ssize_t argcount, void** byref, struct byref_attr* byref_attr)
{
    Py_ssize_t i;
    assert(byref != NULL);
    for (i = 0; i <= argcount; i++) {
        if (byref[i] != NULL) {
            if (byref_attr[i].token != 0) {
                PyObjC_FreeCArray(byref_attr[i].token, &(byref_attr[i].view));

            } else {
                PyMem_Free(byref[i]);
            }
            byref[i]            = NULL;
            byref_attr[i].token = 0;
        }
        Py_XDECREF(byref_attr[i].obj);
        byref_attr[i].obj = (PyObject* _Nonnull)NULL;
    }
}

#ifndef __arm64__
int
PyObjCRT_ResultUsesStret(const char* typestr)
{
    Py_ssize_t resultSize = PyObjCRT_SizeOfReturnType(typestr);
    if (resultSize == -1) {
        return -1;
    }

    if (*typestr == _C_STRUCT_B
        && (resultSize > SMALL_STRUCT_LIMIT
            /* darwin/x86-64 ABI is slightly odd ;-) */
            || (resultSize != 1 && resultSize != 2 && resultSize != 4 && resultSize != 8
                && resultSize != 16))) {

        return 1;
    } else {
        return 0;
    }
}
#endif /* !__arm64__ */

PyObject* _Nullable PyObjCFFI_Caller(PyObject* aMeth, PyObject* self,
                                     PyObject* const* args, size_t nargs)
{
    Py_ssize_t             argbuf_len      = 0;
    Py_ssize_t             argbuf_cur      = 0;
    unsigned char*         argbuf          = NULL;
    Py_ssize_t             byref_in_count  = 0;
    Py_ssize_t             byref_out_count = 0;
    Py_ssize_t             plain_count     = 0;
    PyObjCMethodSignature* methinfo;
    PyObjCNativeSelector*  meth        = (PyObjCNativeSelector*)aMeth;
    PyObject*              objc_result = NULL;
    PyObject*              result      = NULL;
    id                     self_obj    = nil;
    struct objc_super      super;
    struct objc_super*     superPtr;
    ffi_cif                cif;
    ffi_type*              arglist[MAX_ARGCOUNT];
    void*                  values[MAX_ARGCOUNT];
    struct byref_attr      byref_attr[MAX_ARGCOUNT] = {BYREF_ATTR_INIT};
    void*                  byref[MAX_ARGCOUNT]      = {0};
    Py_ssize_t             arg_count                = 0;
    Py_ssize_t             r;
    void*                  msgResult;
    Py_ssize_t             resultSize;
#ifndef __arm64__
    int useStret;
#endif
    int         flags;
    SEL         theSel;
    BOOL        variadicAllArgs = NO;
    const char* rettype;

    if (PyObjCIMP_Check(aMeth)) {
        methinfo = (PyObjCMethodSignature* _Nonnull)PyObjCIMP_GetSignature(aMeth);
        flags    = PyObjCIMP_GetFlags(aMeth);

    } else {
        methinfo = PyObjCSelector_GetMetadata(aMeth);
        if (methinfo == NULL) { // LCOV_BR_EXCL_LINE
            return NULL;        // LCOV_EXCL_LINE
        }
        flags = meth->base.sel_flags;
    }

    rettype = methinfo->rettype->type;
    assert(rettype != NULL);
    variadicAllArgs = methinfo->variadic
                      && (methinfo->null_terminated_array || methinfo->arrayArg != -1);

    if (methinfo->suggestion != NULL) {
        PyErr_SetObject(PyExc_TypeError, methinfo->suggestion);
        Py_CLEAR(methinfo);
        return NULL;
    }

    if (Py_SIZE(methinfo) >= 127) { // LCOV_BR_EXCL_LINE
        // LCOV_EXCL_START
        PyErr_Format(PyObjCExc_Error,
                     "wrapping a function with %ld arguments, at most 126 "
                     "are supported",
                     Py_SIZE(methinfo));
        Py_CLEAR(methinfo);
        return NULL;
        // LCOV_EXCL_STOP
    }

    resultSize = PyObjCRT_SizeOfReturnType(rettype);
    if (resultSize == -1) { // LCOV_BR_EXCL_LINE
        return NULL;        // LCOV_EXCL_LINE
    }

    /* First count the number of by reference parameters, and the number
     * of bytes of storage needed for them. Note that arguments 0 and 1
     * are self and the selector, no need to count those.
     */
    argbuf_len = align(resultSize, sizeof(void*));
    r          = PyObjCFFI_CountArguments(methinfo, 2, &byref_in_count, &byref_out_count,
                                          &plain_count, &argbuf_len, &variadicAllArgs);
    if (r == -1) { // LCOV_BR_EXCL_LINE
        // LCOV_EXCL_START
        Py_CLEAR(methinfo);
        return NULL;
        // LCOV_EXCL_STOP
    }

    /*
     * We need input arguments for every normal argument and for every
     * input argument that is passed by reference.
     */
    if (unlikely(variadicAllArgs)) {
        if (byref_in_count != 0 || byref_out_count != 0) {
            PyErr_Format(PyExc_TypeError, "printf format with by-ref args not supported");
            Py_CLEAR(methinfo);
            return NULL;
        }

        if (methinfo->null_terminated_array) {
            if (nargs < (size_t)Py_SIZE(methinfo) - 3) {
                PyErr_Format(PyExc_TypeError, "Need at least %ld arguments, got %ld",
                             Py_SIZE(methinfo) - 3, nargs);
                Py_CLEAR(methinfo);
                return NULL;
            }

        } else if (nargs < (size_t)Py_SIZE(methinfo) - 2) {
            PyErr_Format(PyExc_TypeError, "Need at least %ld arguments, got %ld",
                         Py_SIZE(methinfo) - 2, nargs);
            Py_CLEAR(methinfo);
            return NULL;
        }

        if (nargs > MAX_ARGCOUNT - 1) {
            PyErr_Format(PyExc_TypeError,
                         "At most %d arguments are supported, got %ld arguments",
                         MAX_ARGCOUNT, nargs);
            Py_CLEAR(methinfo);
            return NULL;
        }

    } else if (nargs != (size_t)Py_SIZE(methinfo) - 2) {
        PyErr_Format(PyExc_TypeError, "Need %ld arguments, got %ld",
                     Py_SIZE(methinfo) - 2, nargs);
        Py_CLEAR(methinfo);
        return NULL;
    }

    argbuf = PyMem_Malloc(argbuf_len);
    if (unlikely(argbuf == NULL)) { // LCOV_BR_EXCL_LINE
        // LCOV_EXCL_START
        PyErr_NoMemory();
        return NULL;
        // LCOV_EXCL_STOP
    }

    /* Set 'self' argument, for class methods we use the class */
    if (flags & PyObjCSelector_kCLASS_METHOD) {
        assert(!PyObjCObject_Check(self));
        if (likely(PyObjCClass_Check(self))) {
            self_obj = PyObjCClass_GetClass(self);
        } else if (unlikely(PyObjCObject_Check(self))) { // LCOV_BR_EXCL_LINE
            /* XXX: Calling class methods through an instance should
             * not be possible, needs further verification before
             * dropping this code path.
             */
            // LCOV_EXCL_START
            self_obj = PyObjCObject_GetObject(self);
            assert(self_obj != nil);
            self_obj = object_getClass(self_obj);
            // LCOV_EXCL_STOP
            // LCOV_EXCL_START
        } else if (unlikely(PyType_Check(self)   // LCOV_BR_EXCL_LINE
                            && PyType_IsSubtype( // LCOV_BR_EXCL_LINE
                                (PyTypeObject*)self, &PyObjCMetaClass_Type))) {
            /* XXX: Calling class methods through instances is not possible,
             *      do more checking before removing this code path.
             */
            PyObject* c = PyObjCClass_ClassForMetaClass(self);
            if (c == NULL) {
                self_obj = nil;

            } else {
                self_obj = PyObjCClass_GetClass(c);
            }

        } else {
            PyErr_Format(
                PyExc_TypeError,
                "Need objective-C object or class as self, not an instance of '%s'",
                Py_TYPE(self)->tp_name);
            Py_CLEAR(methinfo);
            return NULL;
        }
        // LCOV_EXCL_STOP

    } else {
        int err;
        if (PyObjCObject_Check(self)) {
            self_obj = PyObjCObject_GetObject(self);

        } else {
            err = depythonify_c_value(@encode(id), self, &self_obj);
            if (err == -1) {        // LCOV_BR_EXCL_LINE
                goto error_cleanup; // LCOV_EXCL_LINE
            }
        }
    }
#ifndef __arm64__
    useStret = 0;
#endif

    if (self_obj == nil) { // LCOV_BR_EXCL_LINE
        /* XXX: This should not be reachable */
        // LCOV_EXCL_START
        PyErr_SetString(PyObjCExc_Error, "Cannot call methods on 'nil'");
        goto error_cleanup;
        // LCOV_EXCL_STOP
    }

    if (unlikely(PyObjCIMP_Check(aMeth))) {
        theSel     = PyObjCIMP_GetSelector(aMeth);
        arglist[0] = &ffi_type_pointer;
        values[0]  = &self_obj;
        arglist[1] = &ffi_type_pointer;
        values[1]  = &theSel;
        msgResult  = argbuf;
        argbuf_cur = align(resultSize, sizeof(void*));

    } else {
        if (meth->base.sel_flags & PyObjCSelector_kCLASS_METHOD) {
            super.super_class = (Class _Nonnull)object_getClass(meth->base.sel_class);
        } else {
            super.super_class = meth->base.sel_class;
        }
        super.receiver = self_obj;

#ifndef __arm64__
        useStret = PyObjCRT_ResultUsesStret(rettype);
        if (useStret == -1) {
            goto error_cleanup;
        }
#endif

        superPtr   = &super;
        arglist[0] = &ffi_type_pointer;
        values[0]  = &superPtr;
        arglist[1] = &ffi_type_pointer;
        values[1]  = &meth->base.sel_selector;
        theSel     = meth->base.sel_selector;
        msgResult  = argbuf;
        argbuf_cur = align(resultSize, sizeof(void*));
    }

    r = PyObjCFFI_ParseArguments(methinfo, 2, args, nargs, argbuf_cur, argbuf, argbuf_len,
                                 byref, byref_attr, arglist, values, &arg_count);
    if (r == -1) {
        goto error_cleanup;
    }

    PyErr_Clear();
    ffi_type* retsig = PyObjCFFI_Typestr2FFI(rettype);
    if (retsig == NULL) // LCOV_BR_EXCL_LINE
        /* Can only fail if CountArguments succeeded with
         * a type that doesn't have a libffi representation
         */
        goto error_cleanup; // LCOV_EXCL_LINE

    if (methinfo->variadic) {
#if PyObjC_BUILD_RELEASE >= 1015

#ifdef __arm64__
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wunguarded-availability-new"
#endif

#ifndef __arm64__
        if (@available(macOS 10.15, *)) {
#endif
            r = ffi_prep_cif_var(&cif, FFI_DEFAULT_ABI, (int)Py_SIZE(methinfo), (int)r,
                                 retsig, arglist);
#ifndef __arm64__
        } else
#endif
#endif

#ifndef __arm64__
        {
            r = ffi_prep_cif(&cif, FFI_DEFAULT_ABI, (int)r, retsig, arglist);
        }
#else
#pragma clang diagnostic pop
#endif
    } else {
        r = ffi_prep_cif(&cif, FFI_DEFAULT_ABI, (int)r, retsig, arglist);
    }
    if (r != FFI_OK) { // LCOV_BR_EXCL_LINE
        // LCOV_EXCL_START
        PyErr_Format(PyObjCExc_Error, "Cannot create FFI CIF for %s: %s",
                     methinfo->signature, PyObjC_ffi_status_str((ffi_status)r));
        goto error_cleanup;
        // LCOV_EXCL_STOP
    }

    /*
     * Init methods steal a reference to self and return a new reference
     */
#if 1
    if (methinfo->initializer) {
        [self_obj retain];
    }
#endif

    Py_BEGIN_ALLOW_THREADS
        @try {
            if (unlikely(PyObjCIMP_Check(aMeth))) {
                ffi_call(&cif, FFI_FN(PyObjCIMP_GetIMP(aMeth)), msgResult, values);
            } else {

#ifdef __arm64__
                ffi_call(&cif, FFI_FN(objc_msgSendSuper), msgResult, values);
#else
                if (unlikely(useStret)) {
                    ffi_call(&cif, FFI_FN(objc_msgSendSuper_stret), msgResult, values);
                } else {
                    ffi_call(&cif, FFI_FN(objc_msgSendSuper), msgResult, values);
                }
#endif
            }

        } @catch (NSObject* localException) {

            PyObjCErr_FromObjC(localException);
        }
    Py_END_ALLOW_THREADS

    if (PyErr_Occurred())
        goto error_cleanup;

    result = PyObjCFFI_BuildResult(methinfo, 2, msgResult, byref, byref_attr,
                                   byref_out_count, values);

    if (methinfo->initializer && (*(id*)msgResult != nil)) {
        [*(id*)msgResult release];
    }

    PyObjCFFI_FreeByRef(arg_count, byref, byref_attr);

    Py_CLEAR(methinfo);
    PyMem_Free(argbuf);
    argbuf   = NULL;
    methinfo = NULL;

    return result;

error_cleanup:

    Py_CLEAR(objc_result);
    Py_CLEAR(result);

    if (methinfo->shortcut_signature) {
        /* pass */
    } else {
        PyObjCFFI_FreeByRef(arg_count, byref, byref_attr);
    }

    if (argbuf) {
        PyMem_Free(argbuf);
        argbuf = NULL;
    }
    Py_CLEAR(methinfo);
    return NULL;
}

PyObject* _Nullable PyObjCFFI_Caller_Simple(PyObject* aMeth, PyObject* self,
                                            PyObject* const* args, size_t nargs)
{
    unsigned char argbuf[SHORTCUT_MAX_ARGBUF];
    void*         values[MAX_ARGCOUNT_SIMPLE];

    Py_ssize_t             argbuf_cur = 0;
    PyObjCMethodSignature* methinfo;
    PyObjCNativeSelector*  meth     = (PyObjCNativeSelector*)aMeth;
    id                     self_obj = nil;
    struct objc_super      super;
    struct objc_super*     superPtr;
    Py_ssize_t             r;
    void*                  msgResult;
    Py_ssize_t             resultSize;
#ifndef __arm64__
    int useStret;
#endif
    int      flags;
    SEL      theSel;
    ffi_cif* cif;

    if (PyObjCIMP_Check(aMeth)) { // LCOV_BR_EXCL_LINE
        methinfo = (PyObjCMethodSignature* _Nonnull)PyObjCIMP_GetSignature(aMeth);
        flags    = PyObjCIMP_GetFlags(aMeth);
        cif      = PyObjCIMP_GetCIF(aMeth);

    } else {
        /* XXX: This function is only used for IMP's, not selectors.
         *      try merging with PyObjCFFI_Caller_SimpleSEL
         */
        // LCOV_EXCL_START
        methinfo = PyObjCSelector_GetMetadata(aMeth);
        if (methinfo == NULL) {
            return NULL;
        }
        flags = meth->base.sel_flags;
        cif   = meth->sel_cif;
        // LCOV_EXCL_STOP
    }

    assert(methinfo->shortcut_signature);
    assert(methinfo->suggestion == NULL);

    if (unlikely(cif == NULL)) {
        cif = PyObjCFFI_CIFForSignature(methinfo);
        if (cif == NULL) { // LCOV_BR_EXCL_LINE
            // LCOV_EXCL_START
            Py_CLEAR(methinfo);
            return NULL;
            // LCOV_EXCL_STOP
        }
        if (PyObjCIMP_Check(aMeth)) {                 // LCOV_BR_EXCL_LINE
            if (PyObjCIMP_SetCIF(aMeth, cif) == -1) { // LCOV_BR_EXCL_LINE
                // LCOV_EXCL_START
                PyObjCFFI_FreeCIF(cif);
                Py_CLEAR(methinfo);
                return NULL;
                // LCOV_EXCL_STOP
            }
        } else {
            assert(!PyObjCBoundSelector_Check(aMeth)); // LCOV_EXCL_LINE
            PyObjCSelector_SET_CIF(aMeth, cif);        // LCOV_EXCL_LINE
        }
    }

    resultSize = methinfo->shortcut_result_size;

    if (nargs != (size_t)Py_SIZE(methinfo) - 2) { /* XXX: can this underflow? */
        PyErr_Format(PyExc_TypeError, "Need %ld arguments, got %ld",
                     Py_SIZE(methinfo) - 1, nargs);
        goto error_cleanup;
    }

    /* Set 'self' argument, for class methods we use the class */
    if (flags & PyObjCSelector_kCLASS_METHOD) {
        if (PyObjCObject_Check(self)) {
            self_obj = PyObjCObject_GetObject(self);
            assert(self_obj != nil);
            self_obj = object_getClass(self_obj);

        } else if (PyObjCClass_Check(self)) {
            self_obj = PyObjCClass_GetClass(self);

        } else if (PyType_Check(self)
                   && PyType_IsSubtype((PyTypeObject*)self, &PyObjCMetaClass_Type)) {
            PyObject* c = PyObjCClass_ClassForMetaClass(self);
            if (c == NULL) {    // LCOV_BR_EXCL_LINE
                self_obj = nil; // LCOV_EXCL_LINE

            } else { // LCOV_EXCL_LINE
                self_obj = PyObjCClass_GetClass(c);
            }

        } else {
            PyErr_Format(
                PyExc_TypeError,
                "Need objective-C object or class as self, not an instance of '%s'",
                Py_TYPE(self)->tp_name);
            goto error_cleanup;
        }

    } else {
        int err;
        if (PyObjCObject_Check(self)) {
            self_obj = PyObjCObject_GetObject(self);

        } else {
            err = depythonify_c_value(@encode(id), self, &self_obj);
            if (err == -1) {
                goto error_cleanup;
            }
        }
    }
#ifndef __arm64__
    useStret = 0;
#endif

    if (self_obj == NULL) {
        PyErr_SetString(PyObjCExc_Error, "Cannot call methods on 'nil'");
        goto error_cleanup;
    }

    if (unlikely(PyObjCIMP_Check(aMeth))) { // LCOV_BR_EXCL_LINE
        theSel     = PyObjCIMP_GetSelector(aMeth);
        values[0]  = &self_obj;
        values[1]  = &theSel;
        msgResult  = argbuf;
        argbuf_cur = align(resultSize, sizeof(void*));

    } else {
        // LCOV_EXCL_START
        if (meth->base.sel_flags & PyObjCSelector_kCLASS_METHOD) {
            super.super_class = (Class _Nonnull)object_getClass(meth->base.sel_class);
        } else {
            super.super_class = meth->base.sel_class;
        }
        super.receiver = self_obj;
#ifndef __arm64__
        useStret = PyObjCRT_ResultUsesStret(methinfo->rettype->type);
        if (useStret == -1) {
            goto error_cleanup;
        }
#endif

        superPtr  = &super;
        values[0] = &superPtr;
        values[1] = &meth->base.sel_selector;
        // theSel     = meth->base.sel_selector;
        msgResult  = argbuf;
        argbuf_cur = align(resultSize, sizeof(void*));
        // LCOV_EXCL_STOP
    }

    /* Ignore 'self' while parsing arguments */
    r = PyObjCFFI_ParseArguments_Simple(methinfo, 2, args, nargs, argbuf_cur, argbuf,
                                        sizeof(argbuf), values);
    if (r == -1) {
        goto error_cleanup;
    }

    /*
     * Init methods steal a reference to self and return a new reference
     */
    if (methinfo->initializer) {
        [self_obj retain];
    }

    Py_BEGIN_ALLOW_THREADS
        @try {
            if (unlikely(PyObjCIMP_Check(aMeth))) { // LCOV_BR_EXCL_LINE
                ffi_call(cif, FFI_FN(PyObjCIMP_GetIMP(aMeth)), msgResult, values);
            } else {
                // LCOV_EXCL_START

#ifdef __arm64__
                ffi_call(cif, FFI_FN(objc_msgSendSuper), msgResult, values);
#else
                if (unlikely(useStret)) {
                    ffi_call(cif, FFI_FN(objc_msgSendSuper_stret), msgResult, values);
                } else {
                    ffi_call(cif, FFI_FN(objc_msgSendSuper), msgResult, values);
                }
#endif
                // LCOV_EXCL_STOP
            }

        } @catch (NSObject* localException) {

            /* XXX: This is allowed because the function acquires the GIL, but
             * that's fairly expensive. Maybe avoid doing that?
             */
            PyObjCErr_FromObjC(localException);
        }
    Py_END_ALLOW_THREADS

    if (PyErr_Occurred())
        goto error_cleanup;

    PyObject* result = PyObjCFFI_BuildResult_Simple(methinfo, msgResult);

    if (methinfo->initializer && (*(id*)msgResult != nil)) {
        [*(id*)msgResult release];
    }

    Py_CLEAR(methinfo);
    return result;

error_cleanup:
    Py_CLEAR(methinfo);
    return NULL;
}

PyObject* _Nullable PyObjCFFI_Caller_SimpleSEL(PyObject* aMeth, PyObject* self,
                                               PyObject* const* args, size_t nargsf)
{
    unsigned char argbuf[256];
    void*         values[MAX_ARGCOUNT_SIMPLE];

    Py_ssize_t             argbuf_cur = 0;
    PyObjCMethodSignature* methinfo;
    PyObjCNativeSelector*  meth     = (PyObjCNativeSelector*)aMeth;
    id                     self_obj = nil;
    struct objc_super      super;
    struct objc_super*     superPtr;
    Py_ssize_t             r;
    void*                  msgResult;
    Py_ssize_t             resultSize;
#ifndef __arm64__
    int useStret;
#endif
    int      flags;
    ffi_cif* cif;

    /* Only called for 'native' selectors */
    assert(PyObjCNativeSelector_Check(aMeth));

    methinfo = meth->base.sel_methinfo;
    flags    = meth->base.sel_flags;
    cif      = meth->sel_cif;

    assert(methinfo != NULL);

    assert(methinfo->shortcut_signature);
    assert(!methinfo->suggestion);

    if (unlikely(cif == NULL)) {
        cif = PyObjCFFI_CIFForSignature(methinfo);
        if (unlikely(cif == NULL)) { // LCOV_BR_EXCL_LINE
            return NULL;             // LCOV_EXCL_LINE
        }
        if (unlikely(PyObjCIMP_Check(aMeth))) { // LCOV_BR_EXCL_LINE
            // LCOV_EXCL_START
            /* XXX: This function is only called in a vectorcall implementation for
             * a selector, not by the implementation of IMP. IMP uses a different
             * variant, check if the two can be merged.
             */
            if (unlikely(PyObjCIMP_SetCIF(aMeth, cif) == -1)) {
                PyObjCFFI_FreeCIF(cif);
                return NULL;
            }
            // LCOV_EXCL_STOP
        } else { // LCOV_EXCL_LINE
            assert(!PyObjCBoundSelector_Check(aMeth));
            PyObjCSelector_SET_CIF(aMeth, cif);
        }
    }

    resultSize = methinfo->shortcut_result_size;
    if (unlikely(PyVectorcall_NARGS(nargsf) != Py_SIZE(methinfo) - 2)) {
        PyErr_Format(PyExc_TypeError, "Need %ld arguments, got %ld",
                     Py_SIZE(methinfo) - 2, PyVectorcall_NARGS(nargsf));
        goto error_cleanup;
    }

    /* Set 'self' argument, for class methods we use the class */
    if (flags & PyObjCSelector_kCLASS_METHOD) {
        assert(!PyObjCObject_Check(self));
        if (likely(PyObjCClass_Check(self))) {
            self_obj = PyObjCClass_GetClass(self);
        } else if (unlikely(PyObjCObject_Check(self))) { // LCOV_BR_EXCL_LINE
            /* XXX: Calling a class method through an instance should
             * not be possible, needs more validation before I remove this
             * code
             */
            // LCOV_EXCL_START
            self_obj = PyObjCObject_GetObject(self);
            assert(self_obj != nil);
            self_obj = object_getClass(self_obj);
            // LCOV_EXCL_STOP

#if 0
            /*  XXX: Caller already performs this validation */
        } else if (PyType_Check(self)
                   && PyType_IsSubtype((PyTypeObject*)self, &PyObjCMetaClass_Type)) {
            PyObject* c = PyObjCClass_ClassForMetaClass(self);
            if (c == NULL) {    // LCOV_BR_EXCL_LINE
                self_obj = nil; // LCOV_EXCL_LINE

            } else { // LCOV_EXCL_LINE
                self_obj = PyObjCClass_GetClass(c);
            }

        } else {
            PyErr_Format(
                PyExc_TypeError,
                "Need objective-C object or class as self, not an instance of '%s'",
                Py_TYPE(self)->tp_name);
            goto error_cleanup;
#endif
        } // LCOV_EXCL_LINE

    } else {
        int err;
        if (likely(PyObjCObject_Check(self))) {
            self_obj = PyObjCObject_GetObject(self);

        } else {
            err = depythonify_c_value(@encode(id), self, &self_obj);
            if (err == -1) {        // LCOV_BR_EXCL_LINE
                goto error_cleanup; // LCOV_EXCL_LINE
            }
        }
    }

    if (unlikely(self_obj == nil)) { // LCOV_BR_EXCL_LINE
        /* XXX: At the moment the only way to get here is a meta class
         * has a Nil Class value, which should never happen.
         */
        // LCOV_EXCL_START
        PyErr_SetString(PyObjCExc_Error, "Cannot call method on 'nil'");
        goto error_cleanup;
        // LCOV_EXCL_STOP
    }

    if (meth->base.sel_flags & PyObjCSelector_kCLASS_METHOD) {
        super.super_class = (Class _Nonnull)object_getClass(meth->base.sel_class);
    } else {
        super.super_class = meth->base.sel_class;
    }
    super.receiver = self_obj;
#ifndef __arm64__
    useStret = PyObjCRT_ResultUsesStret(methinfo->rettype->type);
    if (useStret == -1) {
        goto error_cleanup;
    }
#endif

    superPtr   = &super;
    values[0]  = &superPtr;
    values[1]  = &meth->base.sel_selector;
    msgResult  = argbuf;
    argbuf_cur = align(resultSize, sizeof(void*));

    /* Ignore 'self' while parsing arguments */
    r = PyObjCFFI_ParseArguments_Simple(methinfo, 2, args, PyVectorcall_NARGS(nargsf),
                                        argbuf_cur, argbuf, sizeof(argbuf), values);
    if (r == -1) {
        goto error_cleanup;
    }

    /*
     * Init methods steal a reference to self and return a new reference
     */
#if 1
    if (methinfo->initializer) {
        [self_obj retain];
    }
#endif

    Py_BEGIN_ALLOW_THREADS
        @try {
#ifdef __arm64__
            ffi_call(cif, FFI_FN(objc_msgSendSuper), msgResult, values);
#else
            if (unlikely(useStret)) {
                ffi_call(cif, FFI_FN(objc_msgSendSuper_stret), msgResult, values);
            } else {
                ffi_call(cif, FFI_FN(objc_msgSendSuper), msgResult, values);
            }
#endif

        } @catch (NSObject* localException) { // LCOV_BR_EXCL_LINE

            /* XXX: This is allowed because the function acquires the GIL, but
             * that's fairly expensive. Maybe avoid doing that?
             */
            PyObjCErr_FromObjC(localException);
        }
    Py_END_ALLOW_THREADS

    if (PyErr_Occurred()) /* XXX: Should this before the previous check? */
        goto error_cleanup;

    PyObject* res = PyObjCFFI_BuildResult_Simple(methinfo, msgResult);

    if (methinfo->initializer && (*(id*)msgResult != nil)) {
        [*(id*)msgResult release];
    }

    return res;

error_cleanup:
    return NULL;
}

/*
 * PyObjCFFI_CIFForSignature - Create CIF for a method signature
 *
 * return the CIF, return NULL on error. pArgOffset is set to 1 if the method
 * should be called using objc_sendMsg_sret (using a pointer to the return value
 * as an initial argument), and is set to 0 otherwise.
 */

ffi_cif* _Nullable PyObjCFFI_CIFForSignature(PyObjCMethodSignature* methinfo)
{
    ffi_cif*    cif;
    ffi_type**  cl_arg_types;
    ffi_type*   cl_ret_type;
    const char* rettype;
    ffi_status  rv;
    int         i;

    rettype = methinfo->rettype->type;
    assert(rettype != NULL);

    cl_ret_type = PyObjCFFI_Typestr2FFI(rettype);
    if (cl_ret_type == NULL) {
        return NULL;
    }

    /* Build FFI argumentlist description */
    cl_arg_types = PyMem_Malloc(sizeof(ffi_type*) * (2 + Py_SIZE(methinfo)));
    if (unlikely(cl_arg_types == NULL)) { // LCOV_BR_EXCL_LINE
        // LCOV_EXCL_START
        PyMem_Free(cl_ret_type);
        PyErr_NoMemory();
        return NULL;
        // LCOV_EXCL_STOP
    }

    for (i = 0; i < Py_SIZE(methinfo); i++) {
        cl_arg_types[i] = PyObjCFFI_Typestr2FFI(methinfo->argtype[i]->type);
        if (unlikely(cl_arg_types[i] == NULL)) { // LCOV_BR_EXCL_LINE
            // LCOV_EXCL_START
            PyMem_Free(cl_arg_types);
            return NULL;
            // LCOV_EXCL_STOP
        }
    }

    /* Create the invocation description */
    cif = PyMem_Malloc(sizeof(*cif));
    if (unlikely(cif == NULL)) { // LCOV_BR_EXCL_LINE
        // LCOV_EXCL_START
        PyMem_Free(cl_arg_types);
        PyErr_NoMemory();
        return NULL;
        // LCOV_EXCL_STOP
    }

    if (methinfo->variadic) {
#if PyObjC_BUILD_RELEASE >= 1015
#ifdef __arm64__
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wunguarded-availability-new"
#endif

#ifndef __arm64__
        if (@available(macOS 10.15, *)) {
#endif
            rv = ffi_prep_cif_var(cif, FFI_DEFAULT_ABI, (int)Py_SIZE(methinfo),
                                  (int)Py_SIZE(methinfo), cl_ret_type, cl_arg_types);
#ifndef __arm64__
        } else
#endif
#endif

#ifndef __arm64__
        {
            rv = ffi_prep_cif(cif, FFI_DEFAULT_ABI, (int)Py_SIZE(methinfo), cl_ret_type,
                              cl_arg_types);
        }
#else
#pragma clang diagnostic pop
#endif
    } else {
        rv = ffi_prep_cif(cif, FFI_DEFAULT_ABI, (int)Py_SIZE(methinfo), cl_ret_type,
                          cl_arg_types);
    }

    if (unlikely(rv != FFI_OK)) { // LCOV_BR_EXCL_LINE
        // LCOV_EXCL_START
        PyMem_Free(cif);
        PyMem_Free(cl_arg_types);
        PyErr_Format(PyObjCExc_Error, "Cannot create FFI CIF for %s: %s",
                     methinfo->signature, PyObjC_ffi_status_str(rv));
        return NULL;
        // LCOV_EXCL_STOP
    }

    return cif;
}

/*
 * PyObjCFFI_FreeCIF - Free the CIF created by PyObjCFFI_CIFForSignature
 */
void
PyObjCFFI_FreeCIF(ffi_cif* cif)
{
    if (likely(cif->arg_types)) { // LCOV_BR_EXCL_LINE
        /* ^^^ test is always true due to the context
         * the function is called in.
         */
        PyMem_Free(cif->arg_types);
    }
    PyMem_Free(cif);
}

/*
 * PyObjCFFI_MakeClosure - Create a closure for an Objective-C method
 *
 * Return the closure, or NULL. The 'func' will be called with a CIF object,
 * a pointer to the return value, the argument array and the 'userdata'.
 */
IMP _Nullable PyObjCFFI_MakeClosure(PyObjCMethodSignature* methinfo,
                                    PyObjCFFI_ClosureFunc func, void* userdata)
{
    ffi_cif*     cif;
    ffi_closure* cl;
    void*        codeloc;

    cif = PyObjCFFI_CIFForSignature(methinfo);
    if (cif == NULL) {
        return NULL;
    }

    if (unlikely(alloc_prepped_closure // LCOV_BR_EXCL_LINE
                 (&cl, cif, &codeloc, (void*)func, userdata)
                 == -1)) {
        // LCOV_EXCL_START
        PyErr_SetString(PyObjCExc_Error, "Cannot create libffi closure");
        return NULL;
        // LCOV_EXCL_STOP
    }

    assert(codeloc != NULL);

    return (IMP)codeloc;
}

/*
 * PyObjCFFI_FreeClosure - Free the closure created by PyObjCFFI_MakeClosure
 *
 * Returns the userdata.
 */
void*
PyObjCFFI_FreeClosure(IMP closure)
{
    ffi_cif* cif;
    void*    userdata;

    free_closure_from_codeloc((void*)closure, &cif, &userdata);
    PyObjCFFI_FreeCIF(cif);
    return userdata;
}

/*
 * Call a method IMP using the information in the invocation, and
 * update that invocation with the return value.
 *
 * This is used by the implementation of -forwardInvocation and is
 * not performance critical. To avoid duplicating the logic in
 * method_stub() here this function just constructs a call frame
 * using libffi and calls the IMP through that.
 *
 * The caller is responsible for ensuring that the IMP is not
 * calling forwardInvocation again...
 */
int
PyObjCFFI_CallUsingInvocation(IMP method, NSInvocation* invocation)
{
    int    rv = -1;
    size_t i;
    assert(method != NULL);
    assert(invocation != nil);

    NSMethodSignature* signature = [invocation methodSignature];
    assert(signature != NULL);

    ffi_type*   arglist[MAX_ARGCOUNT];
    void*       values[MAX_ARGCOUNT];
    const char* typestr;

    /* Clear the lists, makes cleaning up easier */
    memset(arglist, 0, sizeof(arglist));
    memset(values, 0, sizeof(values));

    typestr = [signature methodReturnType];
    assert(typestr != NULL);

    arglist[0] = PyObjCFFI_Typestr2FFI(typestr);
    if (unlikely(arglist[0] == NULL)) { // LCOV_BR_EXCL_LINE
        return -1;                      // LCOV_EXCL_LINE
    }
    if (*typestr == _C_VOID) {
        values[0] = NULL;
    } else {
        /*
         * Allocate at least enough memory for a long because
         * at least on arm64 we'll get a buffer when allocating
         * sizeof(type) for small types.
         */
        values[0] =
            PyMem_Malloc(MAX(PyObjCRT_SizeOfType(typestr), (Py_ssize_t)sizeof(long)));
        if (unlikely(values[0] == NULL)) { // LCOV_BR_EXCL_LINE
            // LCOV_EXCL_START
            rv = -1;
            goto cleanup;
            // LCOV_EXCL_STOP
        }
    }

    for (i = 0; i < [signature numberOfArguments]; i++) {
        typestr        = [signature getArgumentTypeAtIndex:i];
        arglist[i + 1] = PyObjCFFI_Typestr2FFI(typestr);
        if (unlikely(arglist[i + 1] == NULL)) { // LCOV_BR_EXCL_LINE
            // LCOV_EXCL_START
            rv = -1;
            goto cleanup;
            // LCOV_EXCL_STOP
        }

        /* See above, allocate at least enough memory for a long */
        values[i + 1] =
            PyMem_Malloc(MAX(PyObjCRT_SizeOfType(typestr), (Py_ssize_t)sizeof(long)));
        if (unlikely(values[i + 1] == NULL)) { // LCOV_BR_EXCL_LINE
            // LCOV_EXCL_START
            rv = -1;
            goto cleanup;
            // LCOV_EXCL_STOP
        }
        memset(values[i + 1], 0, PyObjCRT_SizeOfType(typestr));
        [invocation getArgument:values[i + 1] atIndex:i];
    }

    ffi_cif cif;
    int     r =
        ffi_prep_cif(&cif, FFI_DEFAULT_ABI, (unsigned int)[signature numberOfArguments],
                     arglist[0], arglist + 1);
    if (unlikely(r != FFI_OK)) { // LCOV_BR_EXCL_LINE
        // LCOV_EXCL_START
        rv = -1;
        goto cleanup;
        // LCOV_EXCL_STOP
    }
    Py_BEGIN_ALLOW_THREADS
        @try {
            ffi_call(&cif, FFI_FN(method), values[0], values + 1);
        } @catch (NSObject* localException) { // LCOV_BR_EXCL_LINE

            PyObjCErr_FromObjC(localException);
        }
    Py_END_ALLOW_THREADS

    if (PyErr_Occurred()) {
        rv = -1;
        goto cleanup;
    }

    if (values[0] != NULL) {
        @try {
            [invocation setReturnValue:values[0]]; // LCOV_BR_EXCL_LINE

            // LCOV_EXCL_START
        } @catch (NSObject* localException) {

            PyObjCErr_FromObjC(localException);
            rv = -1;
            goto cleanup;
        }
        // LCOV_EXCL_STOP
    }
    rv = 0;

cleanup:
    for (i = 0; i < MAX_ARGCOUNT; i++) {
        if (values[i] != NULL) {
            PyMem_Free(values[i]);
        }
    }

    return rv;
}

NS_ASSUME_NONNULL_END
