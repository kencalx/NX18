// CPython C-API binding for ARM64 Capstone 5.0.9 (`_nx18_capstone`).
// Exposes the exact surface used by dm/tools/:
//   cs_version(), version(), Cs(arch, mode) with .detail, .skipdata, .reg_name(),
//   .disasm(code, offset, count=0), .disasm_lite(code, offset, count=0),
//   CsInsn with .address, .size, .id, .bytes, .mnemonic, .op_str, .operands,
//   .groups, .writeback, .regs_access(), CsOp with .type, .reg, .imm, .fp,
//   .mem (.base, .index, .disp), .shift (.type, .value), .ext, .access.
#include "nx18_capstone_py.h"

#ifdef NX18_HAS_OFFLINE_SHADERS

#define PY_SSIZE_T_CLEAN
#include <Python.h>
#include <capstone/capstone.h>
#include <string.h>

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
    unsigned int type;
    unsigned int reg;
    int64_t imm;
    double fp;
    PyObject *mem;
    PyObject *shift;
    unsigned int ext;
    uint8_t access;
} CsOpObj;

static void CsOp_dealloc(CsOpObj *self) {
    Py_XDECREF(self->mem);
    Py_XDECREF(self->shift);
    Py_TYPE(self)->tp_free((PyObject *)self);
}

static PyObject *CsOp_get_type(CsOpObj *self, void *c) { (void)c; return PyLong_FromUnsignedLong(self->type); }
static PyObject *CsOp_get_reg(CsOpObj *self, void *c) { (void)c; return PyLong_FromUnsignedLong(self->reg); }
static PyObject *CsOp_get_imm(CsOpObj *self, void *c) { (void)c; return PyLong_FromLongLong(self->imm); }
static PyObject *CsOp_get_fp(CsOpObj *self, void *c) { (void)c; return PyFloat_FromDouble(self->fp); }
static PyObject *CsOp_get_mem(CsOpObj *self, void *c) { (void)c; Py_INCREF(self->mem); return self->mem; }
static PyObject *CsOp_get_shift(CsOpObj *self, void *c) { (void)c; Py_INCREF(self->shift); return self->shift; }
static PyObject *CsOp_get_ext(CsOpObj *self, void *c) { (void)c; return PyLong_FromUnsignedLong(self->ext); }
static PyObject *CsOp_get_access(CsOpObj *self, void *c) { (void)c; return PyLong_FromUnsignedLong(self->access); }

static PyGetSetDef CsOp_getset[] = {
    {"type", (getter)CsOp_get_type, NULL, NULL, NULL},
    {"reg", (getter)CsOp_get_reg, NULL, NULL, NULL},
    {"imm", (getter)CsOp_get_imm, NULL, NULL, NULL},
    {"fp", (getter)CsOp_get_fp, NULL, NULL, NULL},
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

// ---- CsInsn ----
typedef struct {
    PyObject_HEAD
    unsigned int id;
    uint64_t address;
    uint16_t size;
    PyObject *bytes;
    PyObject *mnemonic;
    PyObject *op_str;
    PyObject *operands;
    PyObject *groups;
    PyObject *regs_read;
    PyObject *regs_write;
    int writeback;
    int has_detail;
} CsInsnObj;

static void CsInsn_dealloc(CsInsnObj *self) {
    Py_XDECREF(self->bytes);
    Py_XDECREF(self->mnemonic);
    Py_XDECREF(self->op_str);
    Py_XDECREF(self->operands);
    Py_XDECREF(self->groups);
    Py_XDECREF(self->regs_read);
    Py_XDECREF(self->regs_write);
    Py_TYPE(self)->tp_free((PyObject *)self);
}

static PyObject *CsInsn_regs_access(CsInsnObj *self, PyObject *Py_UNUSED(ignored)) {
    if (!self->has_detail || !self->regs_read || !self->regs_write) {
        PyErr_SetString(PyExc_RuntimeError, "capstone detail mode is disabled");
        return NULL;
    }
    Py_INCREF(self->regs_read);
    Py_INCREF(self->regs_write);
    PyObject *tup = PyTuple_New(2);
    if (!tup) {
        Py_DECREF(self->regs_read);
        Py_DECREF(self->regs_write);
        return NULL;
    }
    PyTuple_SET_ITEM(tup, 0, self->regs_read);
    PyTuple_SET_ITEM(tup, 1, self->regs_write);
    return tup;
}

static PyObject *CsInsn_get_id(CsInsnObj *s, void *c) { (void)c; return PyLong_FromUnsignedLong(s->id); }
static PyObject *CsInsn_get_addr(CsInsnObj *s, void *c) { (void)c; return PyLong_FromUnsignedLongLong(s->address); }
static PyObject *CsInsn_get_size(CsInsnObj *s, void *c) { (void)c; return PyLong_FromUnsignedLong(s->size); }
static PyObject *CsInsn_get_bytes(CsInsnObj *s, void *c) { (void)c; Py_INCREF(s->bytes); return s->bytes; }
static PyObject *CsInsn_get_mnem(CsInsnObj *s, void *c) { (void)c; Py_INCREF(s->mnemonic); return s->mnemonic; }
static PyObject *CsInsn_get_opstr(CsInsnObj *s, void *c) { (void)c; Py_INCREF(s->op_str); return s->op_str; }
static PyObject *CsInsn_get_ops(CsInsnObj *s, void *c) {
    (void)c;
    if (!s->has_detail || !s->operands) { PyErr_SetString(PyExc_RuntimeError, "capstone detail mode is disabled"); return NULL; }
    Py_INCREF(s->operands); return s->operands;
}
static PyObject *CsInsn_get_groups(CsInsnObj *s, void *c) {
    (void)c;
    if (!s->has_detail || !s->groups) { PyErr_SetString(PyExc_RuntimeError, "capstone detail mode is disabled"); return NULL; }
    Py_INCREF(s->groups); return s->groups;
}
static PyObject *CsInsn_get_wb(CsInsnObj *s, void *c) { (void)c; return PyBool_FromLong(s->writeback); }

static PyMethodDef CsInsn_methods[] = {
    {"regs_access", (PyCFunction)CsInsn_regs_access, METH_NOARGS, "Return (regs_read, regs_write)."},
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
    {"writeback", (getter)CsInsn_get_wb, NULL, NULL, NULL},
    {NULL, NULL, NULL, NULL, NULL},
};

static PyTypeObject CsInsnType = {
    PyVarObject_HEAD_INIT(NULL, 0)
    .tp_name = "_nx18_capstone.CsInsn",
    .tp_basicsize = sizeof(CsInsnObj),
    .tp_dealloc = (destructor)CsInsn_dealloc,
    .tp_flags = Py_TPFLAGS_DEFAULT,
    .tp_methods = CsInsn_methods,
    .tp_getset = CsInsn_getset,
};

// ---- Cs ----
typedef struct {
    PyObject_HEAD
    csh handle;
    int detail;
    int skipdata;
} CsObj;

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
    self->detail = 0;
    self->skipdata = 0;
    cs_err err = cs_open((cs_arch)arch, (cs_mode)mode, &self->handle);
    if (err != CS_ERR_OK) {
        PyErr_Format(PyExc_RuntimeError, "cs_open failed: %s", cs_strerror(err));
        return -1;
    }
    return 0;
}

static PyObject *Cs_get_detail(CsObj *self, void *c) { (void)c; return PyBool_FromLong(self->detail); }
static int Cs_set_detail(CsObj *self, PyObject *val, void *c) {
    (void)c;
    if (!self->handle) {
        PyErr_SetString(PyExc_RuntimeError, "capstone handle is closed");
        return -1;
    }
    int flag = PyObject_IsTrue(val);
    if (flag < 0) return -1;
    cs_err err = cs_option(self->handle, CS_OPT_DETAIL, flag ? CS_OPT_ON : CS_OPT_OFF);
    if (err != CS_ERR_OK) {
        PyErr_Format(PyExc_RuntimeError, "cs_option(DETAIL) failed: %s", cs_strerror(err));
        return -1;
    }
    self->detail = flag;
    return 0;
}

static PyObject *Cs_get_skipdata(CsObj *self, void *c) { (void)c; return PyBool_FromLong(self->skipdata); }
static int Cs_set_skipdata(CsObj *self, PyObject *val, void *c) {
    (void)c;
    if (!self->handle) {
        PyErr_SetString(PyExc_RuntimeError, "capstone handle is closed");
        return -1;
    }
    int flag = PyObject_IsTrue(val);
    if (flag < 0) return -1;
    cs_err err = cs_option(self->handle, CS_OPT_SKIPDATA, flag ? CS_OPT_ON : CS_OPT_OFF);
    if (err != CS_ERR_OK) {
        PyErr_Format(PyExc_RuntimeError, "cs_option(SKIPDATA) failed: %s", cs_strerror(err));
        return -1;
    }
    self->skipdata = flag;
    return 0;
}

static PyObject *Cs_reg_name(CsObj *self, PyObject *args) {
    if (!self->handle) {
        PyErr_SetString(PyExc_RuntimeError, "capstone handle is closed");
        return NULL;
    }
    unsigned int reg_id = 0;
    if (!PyArg_ParseTuple(args, "I", &reg_id)) return NULL;
    const char *name = cs_reg_name(self->handle, reg_id);
    if (!name) Py_RETURN_NONE;
    return PyUnicode_FromString(name);
}

static PyObject *make_insn_obj(csh handle, const cs_insn *ins, int detail) {
    CsInsnObj *obj = PyObject_New(CsInsnObj, &CsInsnType);
    if (!obj) return NULL;
    obj->id = ins->id;
    obj->address = ins->address;
    obj->size = ins->size;
    obj->bytes = PyByteArray_FromStringAndSize((const char *)ins->bytes, ins->size);
    obj->mnemonic = PyUnicode_FromString(ins->mnemonic);
    obj->op_str = PyUnicode_FromString(ins->op_str);
    obj->operands = NULL;
    obj->groups = NULL;
    obj->regs_read = NULL;
    obj->regs_write = NULL;
    obj->writeback = 0;
    obj->has_detail = 0;

    if (!obj->bytes || !obj->mnemonic || !obj->op_str) {
        Py_DECREF(obj);
        return NULL;
    }

    if (detail && ins->detail) {
        const cs_detail *d = ins->detail;
        const cs_arm64 *a64 = &d->arm64;
        obj->has_detail = 1;
        obj->writeback = a64->writeback ? 1 : 0;

        obj->groups = PyList_New(d->groups_count);
        if (!obj->groups) { Py_DECREF(obj); return NULL; }
        for (uint8_t i = 0; i < d->groups_count; i++) {
            PyObject *g = PyLong_FromUnsignedLong(d->groups[i]);
            if (!g) { Py_DECREF(obj); return NULL; }
            PyList_SET_ITEM(obj->groups, i, g);
        }

        cs_regs rr, rw;
        uint8_t rrc = 0, rwc = 0;
        if (cs_regs_access(handle, ins, rr, &rrc, rw, &rwc) == CS_ERR_OK) {
            obj->regs_read = PyList_New(rrc);
            obj->regs_write = PyList_New(rwc);
            if (!obj->regs_read || !obj->regs_write) { Py_DECREF(obj); return NULL; }
            for (uint8_t i = 0; i < rrc; i++) {
                PyObject *v = PyLong_FromUnsignedLong(rr[i]);
                if (!v) { Py_DECREF(obj); return NULL; }
                PyList_SET_ITEM(obj->regs_read, i, v);
            }
            for (uint8_t i = 0; i < rwc; i++) {
                PyObject *v = PyLong_FromUnsignedLong(rw[i]);
                if (!v) { Py_DECREF(obj); return NULL; }
                PyList_SET_ITEM(obj->regs_write, i, v);
            }
        } else {
            obj->regs_read = PyList_New(0);
            obj->regs_write = PyList_New(0);
            if (!obj->regs_read || !obj->regs_write) { Py_DECREF(obj); return NULL; }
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
            if (op->type == ARM64_OP_MEM) {
                mem_obj->base = op->mem.base;
                mem_obj->index = op->mem.index;
                mem_obj->disp = op->mem.disp;
            } else {
                mem_obj->base = 0;
                mem_obj->index = 0;
                mem_obj->disp = 0;
            }
            sh_obj->type = op->shift.type;
            sh_obj->value = op->shift.value;

            op_obj->type = op->type;
            op_obj->reg = (op->type == ARM64_OP_REG) ? op->reg : 0;
            op_obj->imm = (op->type == ARM64_OP_IMM) ? op->imm : 0;
            op_obj->fp = (op->type == ARM64_OP_FP) ? op->fp : 0.0;
            op_obj->mem = (PyObject *)mem_obj;
            op_obj->shift = (PyObject *)sh_obj;
            op_obj->ext = op->ext;
            op_obj->access = op->access;
            PyList_SET_ITEM(obj->operands, i, (PyObject *)op_obj);
        }
    }
    return (PyObject *)obj;
}

static PyObject *Cs_disasm(CsObj *self, PyObject *args, PyObject *kwds) {
    if (!self->handle) {
        PyErr_SetString(PyExc_RuntimeError, "capstone handle is closed");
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
        PyObject *item = make_insn_obj(self->handle, &insns[i], self->detail);
        if (!item) {
            Py_DECREF(list);
            cs_free(insns, n);
            return NULL;
        }
        PyList_SET_ITEM(list, (Py_ssize_t)i, item);
    }
    if (insns) cs_free(insns, n);
    return list;
}

static PyObject *Cs_disasm_lite(CsObj *self, PyObject *args, PyObject *kwds) {
    if (!self->handle) {
        PyErr_SetString(PyExc_RuntimeError, "capstone handle is closed");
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
    return list;
}

static PyMethodDef Cs_methods[] = {
    {"disasm", (PyCFunction)Cs_disasm, METH_VARARGS | METH_KEYWORDS, "Disassemble bytes into CsInsn list."},
    {"disasm_lite", (PyCFunction)Cs_disasm_lite, METH_VARARGS | METH_KEYWORDS, "Disassemble bytes into (addr, size, mnem, op_str) tuples."},
    {"reg_name", (PyCFunction)Cs_reg_name, METH_VARARGS, "Return register name string."},
    {NULL, NULL, 0, NULL},
};

static PyGetSetDef Cs_getset[] = {
    {"detail", (getter)Cs_get_detail, (setter)Cs_set_detail, "Enable instruction detail.", NULL},
    {"skipdata", (getter)Cs_get_skipdata, (setter)Cs_set_skipdata, "Skip invalid instructions.", NULL},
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

static PyMethodDef g_cs_methods[] = {
    {"cs_version", mod_cs_version, METH_NOARGS, "Return (major, minor, combined)."},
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

    NX18_CS_ADD_INT("CS_ARCH_ARM64", CS_ARCH_ARM64);
    NX18_CS_ADD_INT("CS_MODE_ARM", CS_MODE_ARM);
    NX18_CS_ADD_INT("CS_MODE_LITTLE_ENDIAN", CS_MODE_LITTLE_ENDIAN);
    NX18_CS_ADD_INT("CS_OPT_DETAIL", CS_OPT_DETAIL);
    NX18_CS_ADD_INT("CS_OPT_SKIPDATA", CS_OPT_SKIPDATA);
    NX18_CS_ADD_INT("CS_OPT_ON", CS_OPT_ON);
    NX18_CS_ADD_INT("CS_OPT_OFF", CS_OPT_OFF);
    NX18_CS_ADD_INT("CS_OP_INVALID", CS_OP_INVALID);
    NX18_CS_ADD_INT("CS_OP_REG", CS_OP_REG);
    NX18_CS_ADD_INT("CS_OP_IMM", CS_OP_IMM);
    NX18_CS_ADD_INT("CS_OP_MEM", CS_OP_MEM);
    NX18_CS_ADD_INT("CS_OP_FP", CS_OP_FP);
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
