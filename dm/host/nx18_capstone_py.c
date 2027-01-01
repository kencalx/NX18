// CPython C-API binding for ARM64 Capstone 5.0.9 (`_nx18_capstone`).
// Exposes full Capstone 5.0.9 ARM64 parity used by dm/tools/ and dm/games/:
//   cs_version(), cs_strerror(), CsError, Cs(arch, mode) with .arch, .mode,
//   .detail, .skipdata, .imm_unsigned, .diet, .x86_reduce, .reg_name(),
//   .insn_name(), .group_name(), .errno(), .disasm(), .disasm_lite(),
//   CsInsn (retaining parent Cs) with .address, .size, .id, .bytes, .mnemonic,
//   .op_str, .operands, .groups, .regs_read, .regs_write, .cc, .update_flags,
//   .writeback, .post_index, .regs_access(), .reg_name(), .insn_name(),
//   .group_name(), .group(), .reg_read(), .reg_write(), .op_count(),
//   .op_find(), .errno(), repr(), and CsOp preserving full cs_arm64_op fields.
#include "nx18_capstone_py.h"

#ifdef NX18_HAS_OFFLINE_SHADERS

#define PY_SSIZE_T_CLEAN
#include <Python.h>
#include <capstone/capstone.h>
#include <string.h>

static PyObject *g_cs_error = NULL;

static void raise_cs_err(int err_code, const char *msg) {
    const char *text = msg ? msg : cs_strerror((cs_err)err_code);
    if (!text) text = "capstone error";
    if (g_cs_error) {
        PyObject *exc = PyObject_CallFunction(g_cs_error, "s", text);
        if (exc) {
            PyObject *py_err = PyLong_FromLong(err_code);
            if (py_err) {
                PyObject_SetAttrString(exc, "errno", py_err);
                Py_DECREF(py_err);
            }
            PyErr_SetObject(g_cs_error, exc);
            Py_DECREF(exc);
            return;
        }
        PyErr_Clear();
    }
    PyErr_SetString(PyExc_RuntimeError, text);
}

// Forward declaration so CsInsn methods can access parent CsObj->handle.
typedef struct {
    PyObject_HEAD
    csh handle;
    int arch;
    int mode;
    int detail;
    int skipdata;
    int imm_unsigned;
} CsObj;

// ---- CsMem ----
typedef struct {
    PyObject_HEAD
    unsigned int base;
    unsigned int index;
    int64_t disp;
} CsMemObj;

static PyObject *CsMem_get_base(CsMemObj *self, void *closure) {
    (void)closure; return PyLong_FromUnsignedLong(self->base);
}
static PyObject *CsMem_get_index(CsMemObj *self, void *closure) {
    (void)closure; return PyLong_FromUnsignedLong(self->index);
}
static PyObject *CsMem_get_disp(CsMemObj *self, void *closure) {
    (void)closure; return PyLong_FromLongLong(self->disp);
}

static PyGetSetDef CsMem_getset[] = {
    {"base", (getter)CsMem_get_base, NULL, "base register", NULL},
    {"index", (getter)CsMem_get_index, NULL, "index register", NULL},
    {"disp", (getter)CsMem_get_disp, NULL, "displacement", NULL},
    {NULL, NULL, NULL, NULL, NULL},
};

static PyTypeObject CsMemType = {
    PyVarObject_HEAD_INIT(NULL, 0)
    .tp_name = "_nx18_capstone.CsMem",
    .tp_basicsize = sizeof(CsMemObj),
    .tp_flags = Py_TPFLAGS_DEFAULT,
    .tp_getset = CsMem_getset,
};

// ---- CsShift ----
typedef struct {
    PyObject_HEAD
    unsigned int type;
    unsigned int value;
} CsShiftObj;

static PyObject *CsShift_get_type(CsShiftObj *self, void *closure) {
    (void)closure; return PyLong_FromUnsignedLong(self->type);
}
static PyObject *CsShift_get_value(CsShiftObj *self, void *closure) {
    (void)closure; return PyLong_FromUnsignedLong(self->value);
}

static PyGetSetDef CsShift_getset[] = {
    {"type", (getter)CsShift_get_type, NULL, "shift type", NULL},
    {"value", (getter)CsShift_get_value, NULL, "shift value", NULL},
    {NULL, NULL, NULL, NULL, NULL},
};

static PyTypeObject CsShiftType = {
    PyVarObject_HEAD_INIT(NULL, 0)
    .tp_name = "_nx18_capstone.CsShift",
    .tp_basicsize = sizeof(CsShiftObj),
    .tp_flags = Py_TPFLAGS_DEFAULT,
    .tp_getset = CsShift_getset,
};

// ---- CsOp ----
typedef struct {
    PyObject_HEAD
    cs_arm64_op raw;
    PyObject *mem;
    PyObject *shift;
} CsOpObj;

static void CsOp_dealloc(CsOpObj *self) {
    Py_XDECREF(self->mem);
    Py_XDECREF(self->shift);
    Py_TYPE(self)->tp_free((PyObject *)self);
}

static PyObject *CsOp_get_type(CsOpObj *self, void *c) { (void)c; return PyLong_FromUnsignedLong((unsigned long)self->raw.type); }
static PyObject *CsOp_get_reg(CsOpObj *self, void *c) { (void)c; return PyLong_FromUnsignedLong((unsigned long)self->raw.reg); }
static PyObject *CsOp_get_imm(CsOpObj *self, void *c) { (void)c; return PyLong_FromLongLong((long long)self->raw.imm); }
static PyObject *CsOp_get_fp(CsOpObj *self, void *c) { (void)c; return PyFloat_FromDouble(self->raw.fp); }
static PyObject *CsOp_get_pstate(CsOpObj *self, void *c) { (void)c; return PyLong_FromLong((long)self->raw.pstate); }
static PyObject *CsOp_get_sys(CsOpObj *self, void *c) { (void)c; return PyLong_FromUnsignedLong((unsigned long)self->raw.sys); }
static PyObject *CsOp_get_prefetch(CsOpObj *self, void *c) { (void)c; return PyLong_FromLong((long)self->raw.prefetch); }
static PyObject *CsOp_get_barrier(CsOpObj *self, void *c) { (void)c; return PyLong_FromLong((long)self->raw.barrier); }
static PyObject *CsOp_get_vector_index(CsOpObj *self, void *c) { (void)c; return PyLong_FromLong((long)self->raw.vector_index); }
static PyObject *CsOp_get_vas(CsOpObj *self, void *c) { (void)c; return PyLong_FromLong((long)self->raw.vas); }
static PyObject *CsOp_get_svcr(CsOpObj *self, void *c) { (void)c; return PyLong_FromUnsignedLong((unsigned long)self->raw.svcr); }
static PyObject *CsOp_get_mem(CsOpObj *self, void *c) { (void)c; Py_INCREF(self->mem); return self->mem; }
static PyObject *CsOp_get_shift(CsOpObj *self, void *c) { (void)c; Py_INCREF(self->shift); return self->shift; }
static PyObject *CsOp_get_ext(CsOpObj *self, void *c) { (void)c; return PyLong_FromUnsignedLong((unsigned long)self->raw.ext); }
static PyObject *CsOp_get_access(CsOpObj *self, void *c) { (void)c; return PyLong_FromUnsignedLong((unsigned long)self->raw.access); }

static PyGetSetDef CsOp_getset[] = {
    {"type", (getter)CsOp_get_type, NULL, NULL, NULL},
    {"reg", (getter)CsOp_get_reg, NULL, NULL, NULL},
    {"imm", (getter)CsOp_get_imm, NULL, NULL, NULL},
    {"fp", (getter)CsOp_get_fp, NULL, NULL, NULL},
    {"pstate", (getter)CsOp_get_pstate, NULL, NULL, NULL},
    {"sys", (getter)CsOp_get_sys, NULL, NULL, NULL},
    {"prefetch", (getter)CsOp_get_prefetch, NULL, NULL, NULL},
    {"barrier", (getter)CsOp_get_barrier, NULL, NULL, NULL},
    {"vector_index", (getter)CsOp_get_vector_index, NULL, NULL, NULL},
    {"vas", (getter)CsOp_get_vas, NULL, NULL, NULL},
    {"svcr", (getter)CsOp_get_svcr, NULL, NULL, NULL},
    {"mem", (getter)CsOp_get_mem, NULL, NULL, NULL},
    {"shift", (getter)CsOp_get_shift, NULL, NULL, NULL},
    {"ext", (getter)CsOp_get_ext, NULL, NULL, NULL},
    {"access", (getter)CsOp_get_access, NULL, NULL, NULL},
    {NULL, NULL, NULL, NULL, NULL},
};

static PyTypeObject CsOpType = {
    PyVarObject_HEAD_INIT(NULL, 0)
    .tp_name = "_nx18_capstone.CsOp",
    .tp_basicsize = sizeof(CsOpObj),
    .tp_dealloc = (destructor)CsOp_dealloc,
    .tp_flags = Py_TPFLAGS_DEFAULT,
    .tp_getset = CsOp_getset,
};

// ---- Name lookup helper shared by Cs and CsInsn ----
static PyObject *name_lookup_with_default(csh handle, const char *(*fn)(csh, unsigned int), PyObject *args) {
    if (!handle) {
        raise_cs_err(CS_ERR_CSH, "capstone handle is closed");
        return NULL;
    }
    unsigned int item_id = 0;
    PyObject *def = Py_None;
    if (!PyArg_ParseTuple(args, "I|O", &item_id, &def)) return NULL;
    const char *name = fn(handle, item_id);
    if (!name) {
        Py_INCREF(def);
        return def;
    }
    return PyUnicode_FromString(name);
}

// ---- CsInsn ----
typedef struct {
    PyObject_HEAD
    PyObject *cs;
    unsigned int id;
    uint64_t address;
    uint16_t size;
    PyObject *bytes;
    PyObject *mnemonic;
    PyObject *op_str;
    PyObject *operands;
    PyObject *groups;
    PyObject *impl_regs_read;
    PyObject *impl_regs_write;
    PyObject *all_regs_read;
    PyObject *all_regs_write;
    unsigned int cc;
    int update_flags;
    int writeback;
    int post_index;
    int has_detail;
} CsInsnObj;

static void CsInsn_dealloc(CsInsnObj *self) {
    Py_XDECREF(self->cs);
    Py_XDECREF(self->bytes);
    Py_XDECREF(self->mnemonic);
    Py_XDECREF(self->op_str);
    Py_XDECREF(self->operands);
    Py_XDECREF(self->groups);
    Py_XDECREF(self->impl_regs_read);
    Py_XDECREF(self->impl_regs_write);
    Py_XDECREF(self->all_regs_read);
    Py_XDECREF(self->all_regs_write);
    Py_TYPE(self)->tp_free((PyObject *)self);
}

static csh CsInsn_get_handle(CsInsnObj *self) {
    if (!self->cs) {
        raise_cs_err(CS_ERR_CSH, "capstone handle is closed");
        return 0;
    }
    csh h = ((CsObj *)self->cs)->handle;
    if (!h) {
        raise_cs_err(CS_ERR_CSH, "capstone handle is closed");
        return 0;
    }
    return h;
}

static int CsInsn_check_detail(CsInsnObj *self) {
    if (self->id == 0) {
        raise_cs_err(CS_ERR_SKIPDATA, "capstone skipdata instruction has no detail");
        return 0;
    }
    if (!self->has_detail) {
        raise_cs_err(CS_ERR_DETAIL, "capstone detail mode is disabled");
        return 0;
    }
    return 1;
}

static PyObject *CsInsn_regs_access(CsInsnObj *self, PyObject *Py_UNUSED(ignored)) {
    if (!CsInsn_check_detail(self)) return NULL;
    if (!self->all_regs_read || !self->all_regs_write) {
        raise_cs_err(CS_ERR_DETAIL, "capstone detail mode is disabled");
        return NULL;
    }
    PyObject *rr = PySequence_List(self->all_regs_read);
    if (!rr) return NULL;
    PyObject *rw = PySequence_List(self->all_regs_write);
    if (!rw) {
        Py_DECREF(rr);
        return NULL;
    }
    PyObject *tup = PyTuple_New(2);
    if (!tup) {
        Py_DECREF(rr);
        Py_DECREF(rw);
        return NULL;
    }
    PyTuple_SET_ITEM(tup, 0, rr);
    PyTuple_SET_ITEM(tup, 1, rw);
    return tup;
}

static PyObject *CsInsn_reg_name(CsInsnObj *self, PyObject *args) {
    csh h = CsInsn_get_handle(self);
    if (!h) return NULL;
    return name_lookup_with_default(h, cs_reg_name, args);
}

static PyObject *CsInsn_insn_name(CsInsnObj *self, PyObject *args) {
    csh h = CsInsn_get_handle(self);
    if (!h) return NULL;
    PyObject *def = Py_None;
    if (!PyArg_ParseTuple(args, "|O", &def)) return NULL;
    if (self->id == 0) {
        Py_INCREF(def);
        return def;
    }
    const char *name = cs_insn_name(h, self->id);
    if (!name) {
        Py_INCREF(def);
        return def;
    }
    return PyUnicode_FromString(name);
}

static PyObject *CsInsn_group_name(CsInsnObj *self, PyObject *args) {
    csh h = CsInsn_get_handle(self);
    if (!h) return NULL;
    return name_lookup_with_default(h, cs_group_name, args);
}

static PyObject *CsInsn_group(CsInsnObj *self, PyObject *args) {
    if (!CsInsn_check_detail(self)) return NULL;
    PyObject *gid = NULL;
    if (!PyArg_ParseTuple(args, "O", &gid)) return NULL;
    int found = self->groups ? PySequence_Contains(self->groups, gid) : 0;
    if (found < 0) return NULL;
    return PyBool_FromLong(found);
}

static PyObject *CsInsn_reg_read(CsInsnObj *self, PyObject *args) {
    if (!CsInsn_check_detail(self)) return NULL;
    PyObject *rid = NULL;
    if (!PyArg_ParseTuple(args, "O", &rid)) return NULL;
    int found = self->impl_regs_read ? PySequence_Contains(self->impl_regs_read, rid) : 0;
    if (found < 0) return NULL;
    return PyBool_FromLong(found);
}

static PyObject *CsInsn_reg_write(CsInsnObj *self, PyObject *args) {
    if (!CsInsn_check_detail(self)) return NULL;
    PyObject *rid = NULL;
    if (!PyArg_ParseTuple(args, "O", &rid)) return NULL;
    int found = self->impl_regs_write ? PySequence_Contains(self->impl_regs_write, rid) : 0;
    if (found < 0) return NULL;
    return PyBool_FromLong(found);
}

static PyObject *CsInsn_op_count(CsInsnObj *self, PyObject *args) {
    if (!CsInsn_check_detail(self)) return NULL;
    unsigned int op_type = 0;
    if (!PyArg_ParseTuple(args, "I", &op_type)) return NULL;
    Py_ssize_t n = self->operands ? PyList_GET_SIZE(self->operands) : 0;
    Py_ssize_t count = 0;
    for (Py_ssize_t i = 0; i < n; i++) {
        CsOpObj *op = (CsOpObj *)PyList_GET_ITEM(self->operands, i);
        if ((unsigned int)op->raw.type == op_type) count++;
    }
    return PyLong_FromSsize_t(count);
}

static PyObject *CsInsn_op_find(CsInsnObj *self, PyObject *args) {
    if (!CsInsn_check_detail(self)) return NULL;
    unsigned int op_type = 0;
    int position = 0;
    if (!PyArg_ParseTuple(args, "Ii", &op_type, &position)) return NULL;
    Py_ssize_t n = self->operands ? PyList_GET_SIZE(self->operands) : 0;
    int count = 0;
    for (Py_ssize_t i = 0; i < n; i++) {
        PyObject *item = PyList_GET_ITEM(self->operands, i);
        CsOpObj *op = (CsOpObj *)item;
        if ((unsigned int)op->raw.type == op_type) {
            count++;
            if (count == position) {
                Py_INCREF(item);
                return item;
            }
        }
    }
    Py_RETURN_NONE;
}

static PyObject *CsInsn_errno(CsInsnObj *self, PyObject *Py_UNUSED(ignored)) {
    csh h = CsInsn_get_handle(self);
    if (!h) return NULL;
    return PyLong_FromLong((long)cs_errno(h));
}

static PyObject *CsInsn_repr(CsInsnObj *self) {
    static const char hex_digits[] = "0123456789abcdef";
    char hexbuf[64];
    Py_ssize_t blen = PyByteArray_Check(self->bytes) ? PyByteArray_GET_SIZE(self->bytes) : 0;
    if (blen > 24) blen = 24;
    const unsigned char *raw = blen > 0 ? (const unsigned char *)PyByteArray_AS_STRING(self->bytes) : NULL;
    for (Py_ssize_t i = 0; i < blen; i++) {
        hexbuf[i * 2] = hex_digits[(raw[i] >> 4) & 0xf];
        hexbuf[i * 2 + 1] = hex_digits[raw[i] & 0xf];
    }
    hexbuf[blen * 2] = '\0';
    return PyUnicode_FromFormat("<CsInsn 0x%llx [%s]: %U %U>",
                                (unsigned long long)self->address,
                                hexbuf,
                                self->mnemonic,
                                self->op_str);
}

static PyObject *CsInsn_get_id(CsInsnObj *s, void *c) { (void)c; return PyLong_FromUnsignedLong(s->id); }
static PyObject *CsInsn_get_addr(CsInsnObj *s, void *c) { (void)c; return PyLong_FromUnsignedLongLong(s->address); }
static PyObject *CsInsn_get_size(CsInsnObj *s, void *c) { (void)c; return PyLong_FromUnsignedLong(s->size); }
static PyObject *CsInsn_get_bytes(CsInsnObj *s, void *c) { (void)c; Py_INCREF(s->bytes); return s->bytes; }
static PyObject *CsInsn_get_mnem(CsInsnObj *s, void *c) { (void)c; Py_INCREF(s->mnemonic); return s->mnemonic; }
static PyObject *CsInsn_get_opstr(CsInsnObj *s, void *c) { (void)c; Py_INCREF(s->op_str); return s->op_str; }
static PyObject *CsInsn_get_ops(CsInsnObj *s, void *c) {
    (void)c;
    if (!CsInsn_check_detail(s) || !s->operands) return NULL;
    Py_INCREF(s->operands); return s->operands;
}
static PyObject *CsInsn_get_groups(CsInsnObj *s, void *c) {
    (void)c;
    if (!CsInsn_check_detail(s) || !s->groups) return NULL;
    return PySequence_List(s->groups);
}
static PyObject *CsInsn_get_regs_read(CsInsnObj *s, void *c) {
    (void)c;
    if (!CsInsn_check_detail(s) || !s->impl_regs_read) return NULL;
    return PySequence_List(s->impl_regs_read);
}
static PyObject *CsInsn_get_regs_write(CsInsnObj *s, void *c) {
    (void)c;
    if (!CsInsn_check_detail(s) || !s->impl_regs_write) return NULL;
    return PySequence_List(s->impl_regs_write);
}
static PyObject *CsInsn_get_cc(CsInsnObj *s, void *c) {
    (void)c;
    if (!CsInsn_check_detail(s)) return NULL;
    return PyLong_FromUnsignedLong(s->cc);
}
static PyObject *CsInsn_get_update_flags(CsInsnObj *s, void *c) {
    (void)c;
    if (!CsInsn_check_detail(s)) return NULL;
    return PyBool_FromLong(s->update_flags);
}
static PyObject *CsInsn_get_wb(CsInsnObj *s, void *c) {
    (void)c;
    if (!CsInsn_check_detail(s)) return NULL;
    return PyBool_FromLong(s->writeback);
}
static PyObject *CsInsn_get_post_index(CsInsnObj *s, void *c) {
    (void)c;
    if (!CsInsn_check_detail(s)) return NULL;
    return PyBool_FromLong(s->post_index);
}

static PyMethodDef CsInsn_methods[] = {
    {"regs_access", (PyCFunction)CsInsn_regs_access, METH_NOARGS, "Return (regs_read, regs_write)."},
    {"reg_name", (PyCFunction)CsInsn_reg_name, METH_VARARGS, "Return register name string or default."},
    {"insn_name", (PyCFunction)CsInsn_insn_name, METH_VARARGS, "Return instruction name string or default."},
    {"group_name", (PyCFunction)CsInsn_group_name, METH_VARARGS, "Return group name string or default."},
    {"group", (PyCFunction)CsInsn_group, METH_VARARGS, "Return whether instruction belongs to group_id."},
    {"reg_read", (PyCFunction)CsInsn_reg_read, METH_VARARGS, "Return whether instruction implicitly reads reg_id."},
    {"reg_write", (PyCFunction)CsInsn_reg_write, METH_VARARGS, "Return whether instruction implicitly writes reg_id."},
    {"op_count", (PyCFunction)CsInsn_op_count, METH_VARARGS, "Return count of operands matching op_type."},
    {"op_find", (PyCFunction)CsInsn_op_find, METH_VARARGS, "Return 1-based position-th operand matching op_type."},
    {"errno", (PyCFunction)CsInsn_errno, METH_NOARGS, "Return last Capstone error code."},
    {NULL, NULL, 0, NULL},
};

static PyGetSetDef CsInsn_getset[] = {
    {"id", (getter)CsInsn_get_id, NULL, NULL, NULL},
    {"address", (getter)CsInsn_get_addr, NULL, NULL, NULL},
    {"size", (getter)CsInsn_get_size, NULL, NULL, NULL},
    {"bytes", (getter)CsInsn_get_bytes, NULL, NULL, NULL},
    {"mnemonic", (getter)CsInsn_get_mnem, NULL, NULL, NULL},
    {"op_str", (getter)CsInsn_get_opstr, NULL, NULL, NULL},
    {"operands", (getter)CsInsn_get_ops, NULL, NULL, NULL},
    {"groups", (getter)CsInsn_get_groups, NULL, NULL, NULL},
    {"regs_read", (getter)CsInsn_get_regs_read, NULL, NULL, NULL},
    {"regs_write", (getter)CsInsn_get_regs_write, NULL, NULL, NULL},
    {"cc", (getter)CsInsn_get_cc, NULL, NULL, NULL},
    {"update_flags", (getter)CsInsn_get_update_flags, NULL, NULL, NULL},
    {"writeback", (getter)CsInsn_get_wb, NULL, NULL, NULL},
    {"post_index", (getter)CsInsn_get_post_index, NULL, NULL, NULL},
    {NULL, NULL, NULL, NULL, NULL},
};

static PyTypeObject CsInsnType = {
    PyVarObject_HEAD_INIT(NULL, 0)
    .tp_name = "_nx18_capstone.CsInsn",
    .tp_basicsize = sizeof(CsInsnObj),
    .tp_dealloc = (destructor)CsInsn_dealloc,
    .tp_repr = (reprfunc)CsInsn_repr,
    .tp_flags = Py_TPFLAGS_DEFAULT,
    .tp_methods = CsInsn_methods,
    .tp_getset = CsInsn_getset,
};

// ---- Cs ----
static void Cs_dealloc(CsObj *self) {
    if (self->handle) {
        cs_close(&self->handle);
        self->handle = 0;
    }
    Py_TYPE(self)->tp_free((PyObject *)self);
}

static int Cs_init(CsObj *self, PyObject *args, PyObject *kwds) {
    static const char *kwlist[] = {"arch", "mode", NULL};
    int arch = CS_ARCH_ARM64;
    int mode = CS_MODE_ARM;
    if (!PyArg_ParseTupleAndKeywords(args, kwds, "ii", (char **)kwlist, &arch, &mode)) {
        return -1;
    }
    if (self->handle) cs_close(&self->handle);
    self->arch = arch;
    self->mode = mode;
    self->detail = 0;
    self->skipdata = 0;
    self->imm_unsigned = 0;
    cs_err err = cs_open((cs_arch)arch, (cs_mode)mode, &self->handle);
    if (err != CS_ERR_OK) {
        raise_cs_err((int)err, cs_strerror(err));
        return -1;
    }
    return 0;
}

static PyObject *Cs_get_arch(CsObj *self, void *c) { (void)c; return PyLong_FromLong(self->arch); }
static PyObject *Cs_get_mode(CsObj *self, void *c) { (void)c; return PyLong_FromLong(self->mode); }
static int Cs_set_mode(CsObj *self, PyObject *val, void *c) {
    (void)c;
    if (!self->handle) {
        raise_cs_err(CS_ERR_CSH, "capstone handle is closed");
        return -1;
    }
    long mode = PyLong_AsLong(val);
    if (mode == -1 && PyErr_Occurred()) return -1;
    cs_err err = cs_option(self->handle, CS_OPT_MODE, (size_t)mode);
    if (err != CS_ERR_OK) {
        raise_cs_err((int)err, cs_strerror(err));
        return -1;
    }
    self->mode = (int)mode;
    return 0;
}

static PyObject *Cs_get_detail(CsObj *self, void *c) { (void)c; return PyBool_FromLong(self->detail); }
static int Cs_set_detail(CsObj *self, PyObject *val, void *c) {
    (void)c;
    if (!self->handle) {
        raise_cs_err(CS_ERR_CSH, "capstone handle is closed");
        return -1;
    }
    int flag = PyObject_IsTrue(val);
    if (flag < 0) return -1;
    cs_err err = cs_option(self->handle, CS_OPT_DETAIL, flag ? CS_OPT_ON : CS_OPT_OFF);
    if (err != CS_ERR_OK) {
        raise_cs_err((int)err, cs_strerror(err));
        return -1;
    }
    self->detail = flag;
    return 0;
}

static PyObject *Cs_get_skipdata(CsObj *self, void *c) { (void)c; return PyBool_FromLong(self->skipdata); }
static int Cs_set_skipdata(CsObj *self, PyObject *val, void *c) {
    (void)c;
    if (!self->handle) {
        raise_cs_err(CS_ERR_CSH, "capstone handle is closed");
        return -1;
    }
    int flag = PyObject_IsTrue(val);
    if (flag < 0) return -1;
    cs_err err = cs_option(self->handle, CS_OPT_SKIPDATA, flag ? CS_OPT_ON : CS_OPT_OFF);
    if (err != CS_ERR_OK) {
        raise_cs_err((int)err, cs_strerror(err));
        return -1;
    }
    self->skipdata = flag;
    return 0;
}

static PyObject *Cs_get_imm_unsigned(CsObj *self, void *c) { (void)c; return PyBool_FromLong(self->imm_unsigned); }
static int Cs_set_imm_unsigned(CsObj *self, PyObject *val, void *c) {
    (void)c;
    if (!self->handle) {
        raise_cs_err(CS_ERR_CSH, "capstone handle is closed");
        return -1;
    }
    int flag = PyObject_IsTrue(val);
    if (flag < 0) return -1;
    cs_err err = cs_option(self->handle, CS_OPT_UNSIGNED, flag ? CS_OPT_ON : CS_OPT_OFF);
    if (err != CS_ERR_OK) {
        raise_cs_err((int)err, cs_strerror(err));
        return -1;
    }
    self->imm_unsigned = flag;
    return 0;
}

static PyObject *Cs_get_diet(CsObj *self, void *c) { (void)self; (void)c; Py_RETURN_FALSE; }
static PyObject *Cs_get_x86_reduce(CsObj *self, void *c) { (void)self; (void)c; Py_RETURN_FALSE; }

static PyObject *Cs_reg_name(CsObj *self, PyObject *args) {
    return name_lookup_with_default(self->handle, cs_reg_name, args);
}

static PyObject *Cs_insn_name(CsObj *self, PyObject *args) {
    return name_lookup_with_default(self->handle, cs_insn_name, args);
}

static PyObject *Cs_group_name(CsObj *self, PyObject *args) {
    return name_lookup_with_default(self->handle, cs_group_name, args);
}

static PyObject *Cs_errno(CsObj *self, PyObject *Py_UNUSED(ignored)) {
    if (!self->handle) {
        raise_cs_err(CS_ERR_CSH, "capstone handle is closed");
        return NULL;
    }
    return PyLong_FromLong((long)cs_errno(self->handle));
}

static PyObject *make_insn_obj(CsObj *cs_obj, const cs_insn *ins, int detail) {
    CsInsnObj *obj = PyObject_New(CsInsnObj, &CsInsnType);
    if (!obj) return NULL;
    obj->cs = NULL;
    obj->id = ins->id;
    obj->address = ins->address;
    obj->size = ins->size;
    obj->bytes = NULL;
    obj->mnemonic = NULL;
    obj->op_str = NULL;
    obj->operands = NULL;
    obj->groups = NULL;
    obj->impl_regs_read = NULL;
    obj->impl_regs_write = NULL;
    obj->all_regs_read = NULL;
    obj->all_regs_write = NULL;
    obj->cc = 0;
    obj->update_flags = 0;
    obj->writeback = 0;
    obj->post_index = 0;
    obj->has_detail = 0;

    Py_INCREF(cs_obj);
    obj->cs = (PyObject *)cs_obj;
    obj->bytes = PyByteArray_FromStringAndSize((const char *)ins->bytes, ins->size);
    obj->mnemonic = PyUnicode_FromString(ins->mnemonic);
    obj->op_str = PyUnicode_FromString(ins->op_str);

    if (!obj->bytes || !obj->mnemonic || !obj->op_str) {
        Py_DECREF(obj);
        return NULL;
    }

    if (detail && ins->detail && ins->id != 0) {
        const cs_detail *d = ins->detail;
        const cs_arm64 *a64 = &d->arm64;
        obj->has_detail = 1;
        obj->cc = (unsigned int)a64->cc;
        obj->update_flags = a64->update_flags ? 1 : 0;
        obj->writeback = a64->writeback ? 1 : 0;
        obj->post_index = a64->post_index ? 1 : 0;

        obj->groups = PyList_New(d->groups_count);
        if (!obj->groups) { Py_DECREF(obj); return NULL; }
        for (uint8_t i = 0; i < d->groups_count; i++) {
            PyObject *g = PyLong_FromUnsignedLong(d->groups[i]);
            if (!g) { Py_DECREF(obj); return NULL; }
            PyList_SET_ITEM(obj->groups, i, g);
        }

        obj->impl_regs_read = PyList_New(d->regs_read_count);
        obj->impl_regs_write = PyList_New(d->regs_write_count);
        if (!obj->impl_regs_read || !obj->impl_regs_write) { Py_DECREF(obj); return NULL; }
        for (uint8_t i = 0; i < d->regs_read_count; i++) {
            PyObject *v = PyLong_FromUnsignedLong(d->regs_read[i]);
            if (!v) { Py_DECREF(obj); return NULL; }
            PyList_SET_ITEM(obj->impl_regs_read, i, v);
        }
        for (uint8_t i = 0; i < d->regs_write_count; i++) {
            PyObject *v = PyLong_FromUnsignedLong(d->regs_write[i]);
            if (!v) { Py_DECREF(obj); return NULL; }
            PyList_SET_ITEM(obj->impl_regs_write, i, v);
        }

        cs_regs rr, rw;
        uint8_t rrc = 0, rwc = 0;
        if (cs_regs_access(cs_obj->handle, ins, rr, &rrc, rw, &rwc) == CS_ERR_OK) {
            obj->all_regs_read = PyList_New(rrc);
            obj->all_regs_write = PyList_New(rwc);
            if (!obj->all_regs_read || !obj->all_regs_write) { Py_DECREF(obj); return NULL; }
            for (uint8_t i = 0; i < rrc; i++) {
                PyObject *v = PyLong_FromUnsignedLong(rr[i]);
                if (!v) { Py_DECREF(obj); return NULL; }
                PyList_SET_ITEM(obj->all_regs_read, i, v);
            }
            for (uint8_t i = 0; i < rwc; i++) {
                PyObject *v = PyLong_FromUnsignedLong(rw[i]);
                if (!v) { Py_DECREF(obj); return NULL; }
                PyList_SET_ITEM(obj->all_regs_write, i, v);
            }
        } else {
            obj->all_regs_read = PyList_New(0);
            obj->all_regs_write = PyList_New(0);
            if (!obj->all_regs_read || !obj->all_regs_write) { Py_DECREF(obj); return NULL; }
        }

        obj->operands = PyList_New(a64->op_count);
        if (!obj->operands) { Py_DECREF(obj); return NULL; }
        for (uint8_t i = 0; i < a64->op_count; i++) {
            const cs_arm64_op *op = &a64->operands[i];
            CsOpObj *op_obj = PyObject_New(CsOpObj, &CsOpType);
            if (op_obj) { op_obj->mem = NULL; op_obj->shift = NULL; }
            CsMemObj *mem_obj = PyObject_New(CsMemObj, &CsMemType);
            CsShiftObj *sh_obj = PyObject_New(CsShiftObj, &CsShiftType);
            if (!op_obj || !mem_obj || !sh_obj) {
                Py_XDECREF(op_obj);
                Py_XDECREF(mem_obj);
                Py_XDECREF(sh_obj);
                Py_DECREF(obj);
                return NULL;
            }
            op_obj->raw = *op;
            mem_obj->base = op->mem.base;
            mem_obj->index = op->mem.index;
            mem_obj->disp = op->mem.disp;
            sh_obj->type = op->shift.type;
            sh_obj->value = op->shift.value;

            op_obj->mem = (PyObject *)mem_obj;
            op_obj->shift = (PyObject *)sh_obj;
            PyList_SET_ITEM(obj->operands, i, (PyObject *)op_obj);
        }
    }
    return (PyObject *)obj;
}

static PyObject *Cs_disasm(CsObj *self, PyObject *args, PyObject *kwds) {
    if (!self->handle) {
        raise_cs_err(CS_ERR_CSH, "capstone handle is closed");
        return NULL;
    }
    static const char *kwlist[] = {"code", "offset", "count", NULL};
    Py_buffer buf = {0};
    unsigned long long offset = 0;
    unsigned long long count = 0;
    if (!PyArg_ParseTupleAndKeywords(args, kwds, "y*K|K", (char **)kwlist, &buf, &offset, &count)) {
        return NULL;
    }
    cs_insn *insns = NULL;
    size_t n = cs_disasm(self->handle, (const uint8_t *)buf.buf, (size_t)buf.len, offset, (size_t)count, &insns);
    PyBuffer_Release(&buf);

    PyObject *list = PyList_New((Py_ssize_t)n);
    if (!list) {
        if (insns) cs_free(insns, n);
        return NULL;
    }
    for (size_t i = 0; i < n; i++) {
        PyObject *item = make_insn_obj(self, &insns[i], self->detail);
        if (!item) {
            Py_DECREF(list);
            cs_free(insns, n);
            return NULL;
        }
        PyList_SET_ITEM(list, (Py_ssize_t)i, item);
    }
    if (insns) cs_free(insns, n);
    PyObject *iter = PyObject_GetIter(list);
    Py_DECREF(list);
    return iter;
}

static PyObject *Cs_disasm_lite(CsObj *self, PyObject *args, PyObject *kwds) {
    if (!self->handle) {
        raise_cs_err(CS_ERR_CSH, "capstone handle is closed");
        return NULL;
    }
    static const char *kwlist[] = {"code", "offset", "count", NULL};
    Py_buffer buf = {0};
    unsigned long long offset = 0;
    unsigned long long count = 0;
    if (!PyArg_ParseTupleAndKeywords(args, kwds, "y*K|K", (char **)kwlist, &buf, &offset, &count)) {
        return NULL;
    }
    cs_insn *insns = NULL;
    size_t n = cs_disasm(self->handle, (const uint8_t *)buf.buf, (size_t)buf.len, offset, (size_t)count, &insns);
    PyBuffer_Release(&buf);

    PyObject *list = PyList_New((Py_ssize_t)n);
    if (!list) {
        if (insns) cs_free(insns, n);
        return NULL;
    }
    for (size_t i = 0; i < n; i++) {
        PyObject *tup = Py_BuildValue("(KHss)",
                                      (unsigned long long)insns[i].address,
                                      (unsigned short)insns[i].size,
                                      insns[i].mnemonic,
                                      insns[i].op_str);
        if (!tup) {
            Py_DECREF(list);
            cs_free(insns, n);
            return NULL;
        }
        PyList_SET_ITEM(list, (Py_ssize_t)i, tup);
    }
    if (insns) cs_free(insns, n);
    PyObject *iter = PyObject_GetIter(list);
    Py_DECREF(list);
    return iter;
}

static PyMethodDef Cs_methods[] = {
    {"disasm", (PyCFunction)Cs_disasm, METH_VARARGS | METH_KEYWORDS, "Disassemble bytes into CsInsn list."},
    {"disasm_lite", (PyCFunction)Cs_disasm_lite, METH_VARARGS | METH_KEYWORDS, "Disassemble bytes into (addr, size, mnem, op_str) tuples."},
    {"reg_name", (PyCFunction)Cs_reg_name, METH_VARARGS, "Return register name string or default."},
    {"insn_name", (PyCFunction)Cs_insn_name, METH_VARARGS, "Return instruction name string or default."},
    {"group_name", (PyCFunction)Cs_group_name, METH_VARARGS, "Return group name string or default."},
    {"errno", (PyCFunction)Cs_errno, METH_NOARGS, "Return last Capstone error code."},
    {NULL, NULL, 0, NULL},
};

static PyGetSetDef Cs_getset[] = {
    {"arch", (getter)Cs_get_arch, NULL, "Architecture ID.", NULL},
    {"mode", (getter)Cs_get_mode, (setter)Cs_set_mode, "Disassembly mode.", NULL},
    {"detail", (getter)Cs_get_detail, (setter)Cs_set_detail, "Enable instruction detail.", NULL},
    {"skipdata", (getter)Cs_get_skipdata, (setter)Cs_set_skipdata, "Skip invalid instructions.", NULL},
    {"imm_unsigned", (getter)Cs_get_imm_unsigned, (setter)Cs_set_imm_unsigned, "Print immediates unsigned.", NULL},
    {"diet", (getter)Cs_get_diet, NULL, "Whether engine was built in diet mode.", NULL},
    {"x86_reduce", (getter)Cs_get_x86_reduce, NULL, "Whether engine was built with x86_reduce.", NULL},
    {NULL, NULL, NULL, NULL, NULL},
};

static PyTypeObject CsType = {
    PyVarObject_HEAD_INIT(NULL, 0)
    .tp_name = "_nx18_capstone.Cs",
    .tp_basicsize = sizeof(CsObj),
    .tp_dealloc = (destructor)Cs_dealloc,
    .tp_flags = Py_TPFLAGS_DEFAULT,
    .tp_init = (initproc)Cs_init,
    .tp_new = PyType_GenericNew,
    .tp_methods = Cs_methods,
    .tp_getset = Cs_getset,
};

static PyObject *mod_cs_version(PyObject *Py_UNUSED(self), PyObject *Py_UNUSED(args)) {
    int major = 0, minor = 0;
    int combined = cs_version(&major, &minor);
    return Py_BuildValue("(iii)", major, minor, combined);
}

static PyObject *mod_cs_strerror(PyObject *Py_UNUSED(self), PyObject *args) {
    int err = 0;
    if (!PyArg_ParseTuple(args, "i", &err)) return NULL;
    const char *msg = cs_strerror((cs_err)err);
    return PyUnicode_FromString(msg ? msg : "");
}

static PyMethodDef g_cs_methods[] = {
    {"cs_version", mod_cs_version, METH_NOARGS, "Return (major, minor, combined)."},
    {"cs_strerror", mod_cs_strerror, METH_VARARGS, "Return error string for Capstone error code."},
    {NULL, NULL, 0, NULL},
};

static PyModuleDef g_cs_module = {
    PyModuleDef_HEAD_INIT,
    "_nx18_capstone",
    "Static ARM64 Capstone 5.0.9 binding for embedded iOS CPython.",
    -1,
    g_cs_methods,
};

PyMODINIT_FUNC PyInit__nx18_capstone(void) {
    if (PyType_Ready(&CsMemType) < 0 ||
        PyType_Ready(&CsShiftType) < 0 ||
        PyType_Ready(&CsOpType) < 0 ||
        PyType_Ready(&CsInsnType) < 0 ||
        PyType_Ready(&CsType) < 0) {
        return NULL;
    }
    PyObject *m = PyModule_Create(&g_cs_module);
    if (!m) return NULL;

    if (!g_cs_error) {
        g_cs_error = PyErr_NewException("_nx18_capstone.CsError", PyExc_RuntimeError, NULL);
        if (!g_cs_error) {
            Py_DECREF(m);
            return NULL;
        }
    }
    Py_INCREF(g_cs_error);
    if (PyModule_AddObject(m, "CsError", g_cs_error) < 0) {
        Py_DECREF(g_cs_error);
        Py_DECREF(m);
        return NULL;
    }

#define NX18_CS_ADD_TYPE(name, typeobj) do { \
        Py_INCREF(&(typeobj)); \
        if (PyModule_AddObject(m, (name), (PyObject *)&(typeobj)) < 0) { \
            Py_DECREF(&(typeobj)); \
            Py_DECREF(m); \
            return NULL; \
        } \
    } while (0)
#define NX18_CS_ADD_INT(name, val) do { \
        if (PyModule_AddIntConstant(m, (name), (val)) < 0) { \
            Py_DECREF(m); \
            return NULL; \
        } \
    } while (0)

    NX18_CS_ADD_TYPE("Cs", CsType);
    NX18_CS_ADD_TYPE("CsInsn", CsInsnType);
    NX18_CS_ADD_TYPE("CsOp", CsOpType);
    NX18_CS_ADD_TYPE("CsMem", CsMemType);
    NX18_CS_ADD_TYPE("CsShift", CsShiftType);

    NX18_CS_ADD_INT("CS_API_MAJOR", CS_API_MAJOR);
    NX18_CS_ADD_INT("CS_API_MINOR", CS_API_MINOR);

    NX18_CS_ADD_INT("CS_ARCH_ARM64", CS_ARCH_ARM64);
    NX18_CS_ADD_INT("CS_ARCH_ALL", CS_ARCH_ALL);

    NX18_CS_ADD_INT("CS_MODE_ARM", CS_MODE_ARM);
    NX18_CS_ADD_INT("CS_MODE_LITTLE_ENDIAN", CS_MODE_LITTLE_ENDIAN);
    NX18_CS_ADD_INT("CS_MODE_BIG_ENDIAN", CS_MODE_BIG_ENDIAN);

    NX18_CS_ADD_INT("CS_OPT_INVALID", CS_OPT_INVALID);
    NX18_CS_ADD_INT("CS_OPT_SYNTAX", CS_OPT_SYNTAX);
    NX18_CS_ADD_INT("CS_OPT_DETAIL", CS_OPT_DETAIL);
    NX18_CS_ADD_INT("CS_OPT_MODE", CS_OPT_MODE);
    NX18_CS_ADD_INT("CS_OPT_MEM", CS_OPT_MEM);
    NX18_CS_ADD_INT("CS_OPT_SKIPDATA", CS_OPT_SKIPDATA);
    NX18_CS_ADD_INT("CS_OPT_SKIPDATA_SETUP", CS_OPT_SKIPDATA_SETUP);
    NX18_CS_ADD_INT("CS_OPT_MNEMONIC", CS_OPT_MNEMONIC);
    NX18_CS_ADD_INT("CS_OPT_UNSIGNED", CS_OPT_UNSIGNED);
    NX18_CS_ADD_INT("CS_OPT_ON", CS_OPT_ON);
    NX18_CS_ADD_INT("CS_OPT_OFF", CS_OPT_OFF);

    NX18_CS_ADD_INT("CS_OP_INVALID", CS_OP_INVALID);
    NX18_CS_ADD_INT("CS_OP_REG", CS_OP_REG);
    NX18_CS_ADD_INT("CS_OP_IMM", CS_OP_IMM);
    NX18_CS_ADD_INT("CS_OP_MEM", CS_OP_MEM);
    NX18_CS_ADD_INT("CS_OP_FP", CS_OP_FP);

    NX18_CS_ADD_INT("CS_GRP_INVALID", CS_GRP_INVALID);
    NX18_CS_ADD_INT("CS_GRP_JUMP", CS_GRP_JUMP);
    NX18_CS_ADD_INT("CS_GRP_CALL", CS_GRP_CALL);
    NX18_CS_ADD_INT("CS_GRP_RET", CS_GRP_RET);
    NX18_CS_ADD_INT("CS_GRP_INT", CS_GRP_INT);
    NX18_CS_ADD_INT("CS_GRP_IRET", CS_GRP_IRET);
    NX18_CS_ADD_INT("CS_GRP_PRIVILEGE", CS_GRP_PRIVILEGE);
    NX18_CS_ADD_INT("CS_GRP_BRANCH_RELATIVE", CS_GRP_BRANCH_RELATIVE);

    NX18_CS_ADD_INT("CS_AC_INVALID", CS_AC_INVALID);
    NX18_CS_ADD_INT("CS_AC_READ", CS_AC_READ);
    NX18_CS_ADD_INT("CS_AC_WRITE", CS_AC_WRITE);

    NX18_CS_ADD_INT("CS_ERR_OK", CS_ERR_OK);
    NX18_CS_ADD_INT("CS_ERR_MEM", CS_ERR_MEM);
    NX18_CS_ADD_INT("CS_ERR_ARCH", CS_ERR_ARCH);
    NX18_CS_ADD_INT("CS_ERR_HANDLE", CS_ERR_HANDLE);
    NX18_CS_ADD_INT("CS_ERR_CSH", CS_ERR_CSH);
    NX18_CS_ADD_INT("CS_ERR_MODE", CS_ERR_MODE);
    NX18_CS_ADD_INT("CS_ERR_OPTION", CS_ERR_OPTION);
    NX18_CS_ADD_INT("CS_ERR_DETAIL", CS_ERR_DETAIL);
    NX18_CS_ADD_INT("CS_ERR_MEMSETUP", CS_ERR_MEMSETUP);
    NX18_CS_ADD_INT("CS_ERR_VERSION", CS_ERR_VERSION);
    NX18_CS_ADD_INT("CS_ERR_DIET", CS_ERR_DIET);
    NX18_CS_ADD_INT("CS_ERR_SKIPDATA", CS_ERR_SKIPDATA);
#undef NX18_CS_ADD_TYPE
#undef NX18_CS_ADD_INT
    if (PyModule_AddStringConstant(m, "__version__", "5.0.9") < 0) {
        Py_DECREF(m);
        return NULL;
    }
    return m;
}

int nx18_capstone_register_inittab(void) {
    return PyImport_AppendInittab("_nx18_capstone", PyInit__nx18_capstone);
}

#else

int nx18_capstone_register_inittab(void) {
    return 0;
}

#endif // NX18_HAS_OFFLINE_SHADERS
