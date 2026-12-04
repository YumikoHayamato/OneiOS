#!/usr/bin/env python3
"""GL IR (what OpenGL ES hands Metal for a GLSL program) as LLVM text.

iOS's OpenGL ES (GLEngine + AppleMetalGLRenderer) compiles a GLSL shader in the app and gives Metal the result with the
private -[MTLDevice newFunctionWithGLESIR:inputsDescription:functionType:]. The IR argument is a pointer to a u32 length
followed by that many bytes; those bytes are what this script reads:

  u32 tag        3 = a recorded stream of LLVM C API calls (GLSL programs); 0 = LLVM bitcode after the tag, 0x0b17c0de =
                 a bitcode wrapper, 1/2 = fixed-function vertex/fragment state, 4 = an ARB program (only 3 is read here)
  u32 ops        number of operations in the stream
  u32 values     size of the value table (entry 0 is null; every value-making operation takes the next entry)
  u32 types      size of the type table (same rule)
  u32 blocks     size of the basic block table (same rule)
  u32 flags      bit 0: instructions carry a NUL-terminated name; bit 1: reduced fast-math flags
  u32 0
  then the operations: one opcode byte (the table OPS below, the order of the system's own operation table) and its
  operands. An operand that names a type, value or block is an index into the table; indices and counts are a
  variable-length integer (a byte below 0x80 is the value; else bits 1-3 + 1 = the number of little-endian bytes that
  follow, bit 0 = fill the rest with ones); strings are NUL-terminated; a real is 8 bytes (double).

The module the stream builds is AIR as Metal's own front end emits it, with typed pointers, the triple air64-apple-ios
and Metal's data layout, the entry "#main" listed in !air.vertex or !air.fragment, and !air.language_version
!{"OpenGL ES GLSL", i32 1, i32 0, i32 0}. On the phone the system's own converter does this (libGLVMPlugin.dylib's
oglCodeGenServiceGenerateIR, which the plug-in calls: patches-555b13d/NativeMetal/0015); this script is the same reading
done here, so that what the plug-in will hand metal2vulkan can be assembled (llvm-as, LLVM 21 or newer) and compiled on
the build machine:

  glir2ll.py dump.bin > shader.ll          (a dump as GL Probe writes it, with or without the u32 length in front)
  glir2ll.py --list dump.bin               (the operations, one a line)
  glir2ll.py --respell dump.bin            (the module as the plug-in makes it: two strings respelled, see respell)

The operations two real programs use (GL Probe's triangle) are checked against what metal2vulkan compiles; the ones no
dump has shown yet are read by their operand layout (taken from the system's readers) and written as the matching LLVM
instruction, except PackVector/UnpackVector, which stop the script; the debug-info ones write nothing.
"""
import struct
import sys

OPS = ("Int64Type Int32Type Int16Type Int8Type Int1Type FloatType HalfType VoidType DoubleType VectorType PointerType "
       "FunctionType AddFunctionAttr AddFunction GetNamedFunction SetGlobalConstant SetInitializer GetParam CreateBuilder "
       "DisposeBuilder AppendBasicBlock GetInsertBlock MoveBasicBlockBefore PositionBuilderAtEnd BuildRetVoid BuildRet "
       "EmitBranch MDNode MDString NamedMetadata ConstInt ConstUint64 ConstReal ConstVector ConstArray ConstNull "
       "ConstAllOnes GetUndef ArrayType StructType TypeOf GetElementType GetNamedType BuildFunctionCall BuildAlloca "
       "BuildLoad BuildStore BuildExtractElement BuildInsertElement BuildShuffleVector BuildGEP BuildInsertValue "
       "BuildExtractValue Add FAdd Sub FSub Mul FMul UDiv SDiv FDiv URem SRem FRem Shl LShr AShr And Or Xor Neg FNeg Not "
       "Trunc ZExt SExt FPToSI FPToUI UIToFP SIToFP FPTrunc FPExt PtrToInt IntToPtr BitCast PointerCast IntCast FPCast "
       "ICmp FCmp Select Switch AddCase Phi AddIncoming GetSwitchDefaultDest Br CondBr DICreate DIDelete DICompileUnit "
       "DIFile DISubProgram SetCurrentLine ClearCurrentLine PackVector UnpackVector CallFunction GetInfinity "
       "AddGlobalInAddressSpace").split()
OP = {name: number for number, name in enumerate(OPS)}

# Operand layouts: t type, v value, b block, u/I integer, B byte, s string, n instruction name (only with flag bit 0),
# d double, Q u64, A[..] counted array, X counted (value, block) pairs.
LAYOUT = {
    'VectorType': 'tu', 'PointerType': 'tu', 'FunctionType': 'tA[t]', 'AddFunctionAttr': 'vu', 'AddFunction': 'st',
    'GetNamedFunction': 's', 'SetGlobalConstant': 'vu', 'SetInitializer': 'vv', 'GetParam': 'vu', 'CreateBuilder': 'B',
    'DisposeBuilder': '', 'AppendBasicBlock': 'vs', 'GetInsertBlock': '', 'MoveBasicBlockBefore': 'bb',
    'PositionBuilderAtEnd': 'b', 'BuildRetVoid': '', 'BuildRet': 'v', 'EmitBranch': 'b', 'MDNode': 'A[v]', 'MDString': 's',
    'NamedMetadata': 'sv', 'ConstInt': 'tBI', 'ConstUint64': 'Q', 'ConstReal': 'td', 'ConstVector': 'A[v]',
    'ConstArray': 'tA[v]', 'ConstNull': 't', 'ConstAllOnes': 't', 'GetUndef': 't', 'ArrayType': 'tu', 'StructType': 'A[t]I',
    'TypeOf': 'v', 'GetElementType': 't', 'GetNamedType': 's', 'BuildFunctionCall': 'vvA[v]', 'BuildAlloca': 'tn',
    'BuildLoad': 'vn', 'BuildStore': 'vv', 'BuildExtractElement': 'vvn', 'BuildInsertElement': 'vvvn',
    'BuildShuffleVector': 'vvvn', 'BuildGEP': 'vA[v]n', 'BuildInsertValue': 'vvIn', 'BuildExtractValue': 'vIn',
    'ICmp': 'uvvn', 'FCmp': 'uvvn', 'Select': 'vvvn', 'Switch': 'vbu', 'AddCase': 'vvb', 'Phi': 'tn', 'AddIncoming': 'vX',
    'GetSwitchDefaultDest': 'v', 'Br': 'b', 'CondBr': 'vbb', 'DICreate': '', 'DIDelete': '', 'DICompileUnit': 's',
    'DIFile': 's', 'DISubProgram': 'vs', 'SetCurrentLine': 'I', 'ClearCurrentLine': '', 'PackVector': 'vt',
    'UnpackVector': 'vt', 'CallFunction': 'stA[v]A[u]n', 'GetInfinity': 't', 'AddGlobalInAddressSpace': 'tsu',
}
BINARY = ('Add FAdd Sub FSub Mul FMul UDiv SDiv FDiv URem SRem FRem Shl LShr AShr And Or Xor').split()
UNARY = ('Neg FNeg Not').split()
CASTS = ('Trunc ZExt SExt FPToSI FPToUI UIToFP SIToFP FPTrunc FPExt PtrToInt IntToPtr BitCast PointerCast IntCast '
         'FPCast').split()
for _name in OPS[:9]:
    LAYOUT[_name] = ''
for _name in BINARY:
    LAYOUT[_name] = 'vvn'
for _name in UNARY:
    LAYOUT[_name] = 'vn'
for _name in CASTS:
    LAYOUT[_name] = 'vtn'
MAKES_TYPE = set(OPS[:12]) | {'ArrayType', 'StructType', 'TypeOf', 'GetElementType', 'GetNamedType'}
MAKES_BLOCK = {'AppendBasicBlock', 'GetInsertBlock', 'GetSwitchDefaultDest'}
MAKES_VALUE = ({'AddFunction', 'GetNamedFunction', 'GetParam', 'BuildRetVoid', 'BuildRet', 'MDNode', 'MDString', 'ConstInt',
                'ConstUint64', 'ConstReal', 'ConstVector', 'ConstArray', 'ConstNull', 'ConstAllOnes', 'GetUndef',
                'BuildFunctionCall', 'BuildAlloca', 'BuildLoad', 'BuildExtractElement', 'BuildInsertElement',
                'BuildShuffleVector', 'BuildGEP', 'BuildInsertValue', 'BuildExtractValue', 'ICmp', 'FCmp', 'Select', 'Switch',
                'Phi', 'DICreate', 'PackVector', 'UnpackVector', 'CallFunction', 'GetInfinity', 'AddGlobalInAddressSpace'}
               | set(BINARY) | set(UNARY) | set(CASTS))
FUNCTION_ATTRIBUTES = ('alwaysinline', 'nounwind', 'noreturn', 'readnone', 'readonly')
DATA_LAYOUT = ('e-p:64:64:64-i1:8:8-i8:8:8-i16:16:16-i32:32:32-i64:64:64-f32:32:32-f64:64:64-v16:16:16-v24:32:32-v32:32:32-'
               'v48:64:64-v64:64:64-v96:128:128-v128:128:128-v192:256:256-v256:256:256-v512:512:512-v1024:1024:1024-n8:16:32')
TRIPLE = 'air64-apple-ios'


class GLIRError(Exception):
    pass


class Reader:
    def __init__(self, data, names):
        self.data, self.at, self.names = data, 0, names

    def need(self, count):
        if self.at + count > len(self.data):
            raise GLIRError('the stream ends inside an operand at byte %d' % self.at)

    def byte(self):
        self.need(1)
        self.at += 1
        return self.data[self.at - 1]

    def integer(self):
        first = self.byte()
        if first < 0x80:
            return first
        count = ((first >> 1) & 7) + 1
        self.need(count)
        value = int.from_bytes(self.data[self.at:self.at + count], 'little')
        self.at += count
        if first & 1:
            value |= (-1 << (8 * count)) & 0xffffffffffffffff
        return value

    def string(self):
        end = self.data.find(b'\0', self.at)
        if end < 0:
            raise GLIRError('a string without its NUL at byte %d' % self.at)
        text = self.data[self.at:end].decode('latin-1')
        self.at = end + 1
        return text

    def operand(self, layout, i):
        kind = layout[i]
        if kind in 'tvbuI':
            return i + 1, self.integer()
        if kind == 'B':
            return i + 1, self.byte()
        if kind == 's':
            return i + 1, self.string()
        if kind == 'n':
            return i + 1, self.string() if self.names else ''
        if kind in 'dQ':
            self.need(8)
            self.at += 8
            return i + 1, struct.unpack_from('<d' if kind == 'd' else '<Q', self.data, self.at - 8)[0]
        if kind == 'A':
            end = layout.index(']', i)
            inner, items = layout[i + 2:end], []
            for _ in range(self.integer()):
                row = [self.operand(inner, k)[1] for k in range(len(inner))]
                items.append(row[0] if len(row) == 1 else tuple(row))
            return end + 1, items
        if kind == 'X':
            return i + 1, [(self.integer(), self.integer()) for _ in range(self.integer())]
        raise GLIRError('layout ' + kind)


def strip_length(data):
    """The stream without the u32 length GL Probe's dumps (and the pointer Metal is given) begin with."""
    if len(data) >= 8 and struct.unpack_from('<I', data, 0)[0] == len(data) - 4:
        return data[4:]
    return data


RESPELLED = ((b'OpenGL ES GLSL', b'Metal'), (b'OpenGL GLSL', b'Metal'),
             (b'air.compile.native_double_disable', b'air.compile.denorms_disable'))
# Functions the converter calls by a name the translator does not know, as the start of a CallFunction's name (the
# operation's byte, 0x6c, then the name): air.mad (a * b + c, what a matrix times a vector is made of) is Metal's air.fma;
# air.mod (GLSL's mod, x - y * floor(x / y)) becomes air.fmod, which is the same for x >= 0 and differs in sign below.
RESPELLED_CALLS = ((b'air.mad.', b'air.fma.'), (b'air.mod.', b'air.fmod.'))


def respell(data):
    """The stream as the plug-in hands it to the system's converter (NativeMetal 0015, glProgramRespelled): the metadata
    strings metal2vulkan's reader of AIR refuses and the functions its lowering does not know, respelled as ones it takes.
    A metadata string is the byte 0x1c, the text and a NUL; nothing in the stream holds a byte offset, so a string may
    change its length."""
    data = strip_length(data)
    head, body = data[:28], data[28:]
    for old, new in RESPELLED:
        body = body.replace(b'\x1c' + old + b'\0', b'\x1c' + new + b'\0')
    for old, new in RESPELLED_CALLS:
        body = body.replace(b'\x6c' + old, b'\x6c' + new)
    return head + body


def parse(data):
    """The header and the operations: a dict with 'ops' = [(offset, name, operands)]."""
    data = strip_length(data)
    if len(data) < 28:
        raise GLIRError('shorter than a header')
    tag, count, values, types, blocks, flags, zero = struct.unpack_from('<7I', data, 0)
    if tag != 3:
        raise GLIRError('tag %#x is not a recorded stream (3)' % tag)
    reader, ops = Reader(data[28:], flags & 1), []
    for _ in range(count):
        at, code = reader.at, reader.byte()
        if code >= len(OPS):
            raise GLIRError('operation %#x at byte %d' % (code, at))
        layout, i, operands = LAYOUT[OPS[code]], 0, []
        while i < len(layout):
            i, value = reader.operand(layout, i)
            operands.append(value)
        ops.append((at, OPS[code], operands))
    return {'ops': ops, 'values': values, 'types': types, 'blocks': blocks, 'flags': flags, 'read': reader.at,
            'size': len(reader.data)}


def listing(module):
    lines, t, v, b = [], 1, 1, 1
    for at, name, operands in module['ops']:
        made = ''
        if name in MAKES_TYPE:
            made, t = 'T%d = ' % t, t + 1
        elif name in MAKES_VALUE:
            made, v = 'V%d = ' % v, v + 1
        elif name in MAKES_BLOCK:
            made, b = 'B%d = ' % b, b + 1
        lines.append('%04x %-7s%s %s' % (at, made, name, ' '.join(repr(o) for o in operands)))
    lines.append('tables: %d types, %d values, %d blocks (header: %d, %d, %d); %d of %d bytes read'
                 % (t, v, b, module['types'], module['values'], module['blocks'], module['read'], module['size']))
    return '\n'.join(lines)


# ---- LLVM text ----------------------------------------------------------------------------------------------------
# Types are tuples: ('int', bits) ('float',) ('half',) ('double',) ('void',) ('vec', element, count)
# ('ptr', pointee, address space) ('fn', result, (parameters)) ('array', element, count) ('struct', (elements), packed)
# ('named', name). The stream's pointers are typed; the text is LLVM's of today (opaque `ptr`), the pointee kept here.
def type_text(t):
    kind = t[0]
    if kind == 'int':
        return 'i%d' % t[1]
    if kind in ('float', 'half', 'double', 'void'):
        return kind
    if kind == 'vec':
        return '<%d x %s>' % (t[2], type_text(t[1]))
    if kind == 'ptr':
        return 'ptr addrspace(%d)' % t[2] if t[2] else 'ptr'
    if kind == 'array':
        return '[%d x %s]' % (t[2], type_text(t[1]))
    if kind == 'struct':
        body = '{ %s }' % ', '.join(type_text(e) for e in t[1]) if t[1] else '{}'
        return '<%s>' % body if t[2] else body
    if kind == 'named':
        return '%' + quoted(t[1])
    if kind == 'fn':
        return '%s (%s)' % (type_text(t[1]), ', '.join(type_text(p) for p in t[2]))
    raise GLIRError('type ' + repr(t))


def quoted(name):
    if name and all(c.isalnum() or c in '._$-' for c in name) and not name[0].isdigit():
        return name
    return '"%s"' % ''.join(c if 32 <= ord(c) < 127 and c not in '"\\' else '\\%02X' % ord(c) for c in name)


def md_string(text):
    return '!"%s"' % ''.join(c if 32 <= ord(c) < 127 and c not in '"\\' else '\\%02X' % ord(c) for c in text)


def real_text(t, number):
    # LLVM's exact form: a double's bits; a float or half constant must be exactly representable (the hex of the value
    # rounded to that type, as a double).
    if t[0] == 'float':
        number = struct.unpack('<f', struct.pack('<f', number))[0]
    elif t[0] == 'half':
        number = struct.unpack('<e', struct.pack('<e', number))[0]
    return '0x%016X' % struct.unpack('<Q', struct.pack('<d', number))[0]


class Value:
    """kind: 'c' constant or instruction result (type + text), 'f' function, 'md' metadata (text), 'g' global."""

    def __init__(self, kind, type_=None, text='', **more):
        self.kind, self.type, self.text = kind, type_, text
        self.__dict__.update(more)

    def typed(self):
        return '%s %s' % (type_text(self.type), self.text)


class Function:
    def __init__(self, name, type_):
        self.name, self.type, self.attributes, self.blocks = name, type_, [], []


class Block:
    def __init__(self, function, label):
        self.function, self.label, self.lines, self.terminated = function, label, [], False


ICMP = {32: 'eq', 33: 'ne', 34: 'ugt', 35: 'uge', 36: 'ult', 37: 'ule', 38: 'sgt', 39: 'sge', 40: 'slt', 41: 'sle'}
FCMP = ('false', 'oeq', 'ogt', 'oge', 'olt', 'ole', 'one', 'ord', 'uno', 'ueq', 'ugt', 'uge', 'ult', 'ule', 'une', 'true')
FLOAT_OPS = {'FAdd', 'FSub', 'FMul', 'FDiv', 'FRem', 'FNeg'}


def is_float(t):
    return t[0] in ('float', 'half', 'double') or (t[0] == 'vec' and is_float(t[1]))


def bits(t):
    return {'half': 16, 'float': 32, 'double': 64}.get(t[0]) or (t[1] if t[0] == 'int' else bits(t[1]))


def to_ll(module):
    """The module the stream builds, as LLVM text."""
    types, values, blocks = [None], [None], [None]
    functions, globals_, named_types, named_md, md_nodes = [], [], [], {}, []
    state = {'block': None, 'fast': '', 'labels': {}}
    reduced = bool(module['flags'] & 2)

    def emit(text):
        block = state['block']
        if block is None:
            raise GLIRError('an instruction with the builder nowhere')
        block.lines.append(text)

    def result(type_, text):
        name = '%%v%d' % len(values)
        emit('%s = %s' % (name, text))
        values.append(Value('c', type_, name))

    def element(t):
        if t[0] in ('ptr', 'vec', 'array'):
            return t[1]
        raise GLIRError('no element type in ' + repr(t))

    def md_operand(v):
        if v is None:
            return 'null'
        if v.kind == 'md':
            return v.text
        if v.kind in ('f', 'g'):
            return 'ptr ' + v.text
        return v.typed()

    def branch(target):
        block = state['block']
        if block is not None and not block.terminated:
            block.lines.append('br label %%%s' % quoted(target.label))
            block.terminated = True

    for at, name, o in module['ops']:
        try:
            if name in OPS[:9]:
                types.append({'Int64Type': ('int', 64), 'Int32Type': ('int', 32), 'Int16Type': ('int', 16),
                              'Int8Type': ('int', 8), 'Int1Type': ('int', 1), 'FloatType': ('float',), 'HalfType': ('half',),
                              'VoidType': ('void',), 'DoubleType': ('double',)}[name])
            elif name == 'VectorType':
                types.append(('vec', types[o[0]], o[1]))
            elif name == 'PointerType':
                types.append(('ptr', types[o[0]], o[1]))
            elif name == 'ArrayType':
                types.append(('array', types[o[0]], o[1]))
            elif name == 'FunctionType':
                types.append(('fn', types[o[0]], tuple(types[i] for i in o[1])))
            elif name == 'StructType':
                types.append(('struct', tuple(types[i] for i in o[0]), bool(o[1])))
            elif name == 'TypeOf':
                types.append(values[o[0]].type)
            elif name == 'GetElementType':
                types.append(element(types[o[0]]))
            elif name == 'GetNamedType':
                if o[0] not in named_types:
                    named_types.append(o[0])
                types.append(('named', o[0]))
            elif name == 'AddFunction':
                function = Function(o[0], types[o[1]])
                functions.append(function)
                values.append(Value('f', ('ptr', function.type, 0), '@' + quoted(o[0]), function=function))
            elif name == 'GetNamedFunction':
                found = [f for f in functions if f.name == o[0]]
                values.append(Value('f', ('ptr', found[0].type, 0), '@' + quoted(o[0]), function=found[0]) if found else None)
            elif name == 'AddFunctionAttr':
                values[o[0]].function.attributes.append(FUNCTION_ATTRIBUTES[o[1]])
            elif name == 'GetParam':
                function = values[o[0]].function
                values.append(Value('c', function.type[2][o[1]], '%%a%d' % o[1]))
            elif name == 'CreateBuilder':
                # the system's flags word: 0x18 with the header's bit 1, else 0x79 for a byte of 0, else every flag
                state['fast'] = 'nnan ninf ' if reduced else ('reassoc nsz arcp contract afn ' if o[0] == 0 else 'fast ')
            elif name == 'DisposeBuilder':
                state['block'] = None
            elif name == 'AppendBasicBlock':
                function = values[o[0]].function
                count = state['labels'].get((function.name, o[1]), 0)
                state['labels'][(function.name, o[1])] = count + 1
                block = Block(function, (o[1] or 'b') + ('.%d' % count if count else ''))
                function.blocks.append(block)
                blocks.append(block)
            elif name == 'GetInsertBlock':
                blocks.append(state['block'])
            elif name == 'MoveBasicBlockBefore':
                moved, before = blocks[o[0]], blocks[o[1]]
                moved.function.blocks.remove(moved)
                moved.function.blocks.insert(moved.function.blocks.index(before), moved)
            elif name == 'PositionBuilderAtEnd':
                state['block'] = blocks[o[0]]
            elif name == 'BuildRetVoid':
                emit('ret void')
                state['block'].terminated = True
                values.append(None)
            elif name == 'BuildRet':
                emit('ret ' + values[o[0]].typed())
                state['block'].terminated = True
                values.append(None)
            elif name == 'EmitBranch':
                # the system's: a branch if the block has no terminator yet, then the builder is nowhere
                branch(blocks[o[0]])
                state['block'] = None
            elif name == 'Br':
                emit('br label %%%s' % quoted(blocks[o[0]].label))
                state['block'].terminated = True
            elif name == 'CondBr':
                emit('br i1 %s, label %%%s, label %%%s' % (values[o[0]].text, quoted(blocks[o[1]].label),
                                                           quoted(blocks[o[2]].label)))
                state['block'].terminated = True
            elif name == 'MDString':
                values.append(Value('md', None, md_string(o[0])))
            elif name == 'MDNode':
                md_nodes.append('!{%s}' % ', '.join(md_operand(values[i]) for i in o[0]))
                values.append(Value('md', None, '!%d' % (len(md_nodes) - 1)))
            elif name == 'NamedMetadata':
                named_md.setdefault(o[0], []).append(values[o[1]].text)
            elif name == 'ConstInt':
                t = types[o[0]]
                number = o[2] & ((1 << t[1]) - 1)
                if number >> (t[1] - 1) and t[1] > 1:
                    number -= 1 << t[1]
                values.append(Value('c', t, ('true' if number else 'false') if t[1] == 1 else str(number)))
            elif name == 'ConstUint64':
                values.append(Value('c', ('int', 64), str(o[0])))
            elif name == 'ConstReal':
                values.append(Value('c', types[o[0]], real_text(types[o[0]], o[1])))
            elif name == 'GetInfinity':
                values.append(Value('c', types[o[0]], real_text(types[o[0]], float('inf'))))
            elif name == 'ConstVector':
                items = [values[i] for i in o[0]]
                values.append(Value('c', ('vec', items[0].type, len(items)), '<%s>' % ', '.join(v.typed() for v in items)))
            elif name == 'ConstArray':
                items = [values[i] for i in o[1]]
                values.append(Value('c', ('array', types[o[0]], len(items)), '[%s]' % ', '.join(v.typed() for v in items)))
            elif name in ('ConstNull', 'ConstAllOnes', 'GetUndef'):
                t = types[o[0]]
                if name == 'GetUndef':
                    text = 'undef'
                elif name == 'ConstNull':
                    text = 'null' if t[0] == 'ptr' else 'zeroinitializer' if t[0] in ('vec', 'array', 'struct', 'named') else \
                        '0' if t[0] == 'int' else real_text(t, 0.0)
                elif t[0] == 'int':
                    text = 'true' if t[1] == 1 else '-1'
                elif t[0] == 'vec' and t[1][0] == 'int':
                    text = 'splat (%s %s)' % (type_text(t[1]), 'true' if t[1][1] == 1 else '-1')
                else:
                    raise GLIRError('all ones of ' + repr(t))
                values.append(Value('c', t, text))
            elif name == 'AddGlobalInAddressSpace':
                t = types[o[0]]
                entry = {'name': o[1], 'type': t, 'space': o[2], 'constant': False, 'init': None}
                globals_.append(entry)
                values.append(Value('g', ('ptr', t, o[2]), '@' + quoted(o[1]), entry=entry))
            elif name == 'SetGlobalConstant':
                values[o[0]].entry['constant'] = bool(o[1])
            elif name == 'SetInitializer':
                values[o[0]].entry['init'] = values[o[1]].text
            elif name == 'BuildAlloca':
                result(('ptr', types[o[0]], 0), 'alloca ' + type_text(types[o[0]]))
            elif name == 'BuildLoad':
                pointer = values[o[0]]
                result(element(pointer.type), 'load %s, %s' % (type_text(element(pointer.type)), pointer.typed()))
            elif name == 'BuildStore':
                emit('store %s, %s' % (values[o[0]].typed(), values[o[1]].typed()))
            elif name == 'BuildExtractElement':
                vector = values[o[0]]
                result(vector.type[1], 'extractelement %s, %s' % (vector.typed(), values[o[1]].typed()))
            elif name == 'BuildInsertElement':
                vector = values[o[0]]
                result(vector.type, 'insertelement %s, %s, %s' % (vector.typed(), values[o[1]].typed(), values[o[2]].typed()))
            elif name == 'BuildShuffleVector':
                a, mask = values[o[0]], values[o[2]]
                result(('vec', a.type[1], mask.type[2]),
                       'shufflevector %s, %s, %s' % (a.typed(), values[o[1]].typed(), mask.typed()))
            elif name == 'BuildGEP':
                pointer, indices = values[o[0]], [values[i] for i in o[1]]
                t = element(pointer.type)
                for index in indices[1:]:
                    t = t[1][int(index.text)] if t[0] == 'struct' else t[1]
                result(('ptr', t, pointer.type[2]), 'getelementptr %s, %s%s' % (
                    type_text(element(pointer.type)), pointer.typed(), ''.join(', ' + i.typed() for i in indices)))
            elif name == 'BuildInsertValue':
                aggregate = values[o[0]]
                result(aggregate.type, 'insertvalue %s, %s, %d' % (aggregate.typed(), values[o[1]].typed(), o[2]))
            elif name == 'BuildExtractValue':
                aggregate = values[o[0]]
                t = aggregate.type[1][o[1]] if aggregate.type[0] == 'struct' else aggregate.type[1]
                result(t, 'extractvalue %s, %d' % (aggregate.typed(), o[1]))
            elif name in BINARY:
                a, b = values[o[0]], values[o[1]]
                result(a.type, '%s %s%s, %s' % (name.lower(), state['fast'] if name in FLOAT_OPS else '', a.typed(), b.text))
            elif name == 'FNeg':
                result(values[o[0]].type, 'fneg %s%s' % (state['fast'], values[o[0]].typed()))
            elif name in ('Neg', 'Not'):
                a = values[o[0]]
                scalar = a.type[1] if a.type[0] == 'vec' else a.type
                constant = '0' if name == 'Neg' else ('true' if scalar[1] == 1 else '-1')
                if a.type[0] == 'vec':
                    constant = 'zeroinitializer' if name == 'Neg' else 'splat (%s %s)' % (type_text(scalar), constant)
                result(a.type, ('sub %s %s, %s' if name == 'Neg' else 'xor %s %s, %s')
                       % ((type_text(a.type), constant, a.text) if name == 'Neg' else (type_text(a.type), a.text, constant)))
            elif name in CASTS:
                a, t = values[o[0]], types[o[1]]
                if name == 'PointerCast' or (name == 'BitCast' and a.type[0] == 'ptr' and t[0] == 'ptr'):
                    # typed pointers only: the same address under another pointee type
                    if a.type[0] != 'ptr' or t[0] != 'ptr':
                        raise GLIRError('a pointer cast between ' + repr(a.type) + ' and ' + repr(t))
                    if a.type[2] != t[2]:
                        result(t, 'addrspacecast %s to %s' % (a.typed(), type_text(t)))
                    else:
                        values.append(Value(a.kind, t, a.text, **{k: v for k, v in a.__dict__.items()
                                                                 if k not in ('kind', 'type', 'text')}))
                    continue
                if a.type == t:
                    values.append(a)
                    continue
                op = name.lower()
                if name == 'IntCast':
                    op = 'trunc' if bits(a.type) > bits(t) else 'sext'
                elif name == 'FPCast':
                    op = 'fptrunc' if bits(a.type) > bits(t) else 'fpext'
                result(t, '%s %s to %s' % (op, a.typed(), type_text(t)))
            elif name in ('ICmp', 'FCmp'):
                a, b = values[o[1]], values[o[2]]
                t = ('vec', ('int', 1), a.type[2]) if a.type[0] == 'vec' else ('int', 1)
                result(t, ('icmp %s %s, %s' % (ICMP[o[0]], a.typed(), b.text)) if name == 'ICmp' else
                       ('fcmp %s%s %s, %s' % (state['fast'], FCMP[o[0]], a.typed(), b.text)))
            elif name == 'Select':
                c, a, b = values[o[0]], values[o[1]], values[o[2]]
                result(a.type, 'select %s, %s, %s' % (c.typed(), a.typed(), b.typed()))
            elif name == 'Phi':
                block = state['block']
                slot = len(block.lines)
                emit(None)
                values.append(Value('c', types[o[0]], '%%v%d' % (len(values)), phi=(block, slot), incoming=[]))
            elif name == 'AddIncoming':
                phi = values[o[0]]
                phi.incoming += ['[ %s, %%%s ]' % (values[v].text, quoted(blocks[b].label)) for v, b in o[1]]
                block, slot = phi.phi
                block.lines[slot] = '%s = phi %s %s' % (phi.text, type_text(phi.type), ', '.join(phi.incoming))
            elif name == 'Switch':
                block = state['block']
                slot = len(block.lines)
                emit(None)
                block.terminated = True
                values.append(Value('c', None, '', switch=(block, slot, values[o[0]], blocks[o[1]]), cases=[]))
                block.lines[slot] = 'switch %s, label %%%s [ ]' % (values[o[0]].typed(), quoted(blocks[o[1]].label))
            elif name == 'AddCase':
                switch = values[o[0]]
                switch.cases.append('%s, label %%%s' % (values[o[1]].typed(), quoted(blocks[o[2]].label)))
                block, slot, on, default = switch.switch
                block.lines[slot] = 'switch %s, label %%%s [ %s ]' % (on.typed(), quoted(default.label), ' '.join(switch.cases))
            elif name == 'GetSwitchDefaultDest':
                blocks.append(values[o[0]].switch[3])
            elif name == 'BuildFunctionCall':
                # the system's: the callee, a value whose leading parameters are forwarded (not seen in a dump), the rest
                callee, arguments = values[o[0]], [values[i] for i in o[2]]
                if o[1]:
                    raise GLIRError('a call that forwards its caller\'s parameters')
                call = 'call %s %s(%s)' % (type_text(callee.function.type[1]), callee.text, ', '.join(a.typed() for a in arguments))
                if callee.function.type[1][0] == 'void':
                    emit(call)
                    values.append(None)
                else:
                    result(callee.function.type[1], call)
            elif name == 'CallFunction':
                # the system's: the function of that name, declared from the result type and the arguments' types (with
                # the listed attributes) where the module has none, then called
                arguments = [values[i] for i in o[2]]
                found = [f for f in functions if f.name == o[0]]
                if not found:
                    function = Function(o[0], ('fn', types[o[1]], tuple(a.type for a in arguments)))
                    function.attributes = [FUNCTION_ATTRIBUTES[i] for i in o[3]]
                    functions.append(function)
                call = 'call %s%s @%s(%s)' % (state['fast'] if is_float(types[o[1]]) else '', type_text(types[o[1]]),
                                             quoted(o[0]), ', '.join(a.typed() for a in arguments))
                if types[o[1]][0] == 'void':
                    emit(call)
                    values.append(None)
                else:
                    result(types[o[1]], call)
            elif name in ('SetCurrentLine', 'ClearCurrentLine', 'DIDelete', 'DICompileUnit', 'DIFile', 'DISubProgram'):
                pass                                                         # debug locations: nothing in the text
            elif name == 'DICreate':
                values.append(None)
            else:
                raise GLIRError('not written as LLVM text yet')
        except GLIRError as error:
            raise GLIRError('%s at byte %d: %s' % (name, at, error))
        except (IndexError, KeyError, AttributeError, TypeError) as error:
            raise GLIRError('%s at byte %d: %r' % (name, at, error))

    out = ['; a GL IR stream as LLVM text (userland/metal/tools/glir2ll.py)', 'target datalayout = "%s"' % DATA_LAYOUT,
           'target triple = "%s"' % TRIPLE, '']
    out += ['%%%s = type opaque' % quoted(n) for n in named_types]
    for g in globals_:
        out.append('@%s = %saddrspace(%d) %s %s %s' % (
            quoted(g['name']), '' if g['init'] is not None else 'external ', g['space'],
            'constant' if g['constant'] else 'global', type_text(g['type']), g['init'] or ''))
    for function in functions:
        attributes = ''.join(' ' + a for a in function.attributes)
        result_type, parameters = function.type[1], function.type[2]
        if not function.blocks:
            out.append('declare %s @%s(%s)%s' % (type_text(result_type), quoted(function.name),
                                                 ', '.join(type_text(p) for p in parameters), attributes))
            continue
        out.append('define %s @%s(%s)%s {' % (type_text(result_type), quoted(function.name), ', '.join(
            '%s %%a%d' % (type_text(p), i) for i, p in enumerate(parameters)), attributes))
        for block in function.blocks:
            out.append('%s:' % quoted(block.label))
            out += ['  ' + line for line in block.lines if line]
            if not block.terminated:
                out.append('  unreachable')
        out += ['}', '']
    for key, nodes in named_md.items():
        out.append('!%s = !{%s}' % (key, ', '.join(nodes)))
    out += ['!%d = %s' % (i, node) for i, node in enumerate(md_nodes)]
    return '\n'.join(out) + '\n'


def main(arguments):
    show_list = '--list' in arguments
    as_plugin = '--respell' in arguments
    paths = [a for a in arguments if not a.startswith('--')]
    if len(paths) != 1:
        sys.stderr.write('usage: glir2ll.py [--list] [--respell] dump.bin\n')
        return 2
    try:
        data = open(paths[0], 'rb').read()
        module = parse(respell(data) if as_plugin else data)
        sys.stdout.write(listing(module) + '\n' if show_list else to_ll(module))
    except GLIRError as error:
        sys.stderr.write('glir2ll: %s\n' % error)
        return 1
    return 0


if __name__ == '__main__':
    sys.exit(main(sys.argv[1:]))
