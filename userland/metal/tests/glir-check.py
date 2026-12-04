#!/usr/bin/env python3
"""Checks of the OpenGL ES program path (patches-555b13d/NativeMetal/0015) that need no phone and no Mac.

  glir-check.py                                   the reader of GL IR streams (tools/glir2ll.py) on a stream made here
  glir-check.py --vertex V.bin --fragment F.bin   two real IRs (GL Probe's glprobe-ir-N.bin): read to their last byte with
                                                  the header's table sizes, respelled as the plug-in respells them,
                                                  written as LLVM text and assembled (llvm-as, LLVM 21 or newer)
    ... --metal2vulkan CLI --profile JSON         and compiled as one render pipeline by the stack's translator: the
                                                  respelled pair must compile (SPIR-V, checked by spirv-val when it is
                                                  installed), the pair as the system writes it must be refused at
                                                  air.language_version, and a variant whose fragment reads a uniform
                                                  through its buffer argument must compile too
  glir-check.py --frontend PATCHED.mm             the patch's Objective-C++ (the frontend with patches-555b13d applied)
                                                  parsed with clang against stand-in headers (tests/glir-frontend-stubs.h):
                                                  the language's errors and -Wall -Wextra, not the SDK's declarations

The IRs are not in the repository (they are what Apple's GLSL compiler made of GL Probe's shaders); GL Probe writes them
to /private/var/mobile/Library/Logs of the guest. The translator's CLI is built from the stack's own sources, the tree
userland/metal/build.sh stages (.cache/gpu-reference/metal2vulkan, the pin with the bridge's and the board's patches):
  RUSTC_BOOTSTRAP=1 cargo build -p metal2vulkan --features cli --bin metal2vulkan
and a profile is any of its crates/metal2vulkan-validation/profiles (vk12-floor.json).
"""
import argparse
import os
import re
import shutil
import struct
import subprocess
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, '..', 'tools'))
import glir2ll  # noqa: E402

OP = glir2ll.OP


def integer(value):
    """The stream's variable-length integer, in its shortest form."""
    if value < 0x80:
        return bytes([value])
    count = max(1, (value.bit_length() + 7) // 8)
    return bytes([0x80 | ((count - 1) << 1)]) + value.to_bytes(count, 'little')


def text(string):
    return string.encode() + b'\0'


def synthetic():
    """A fragment shader as OpenGL ES records one: `gl_FragColor = vec4(0.0, 1.0, 0.0, 1.0)` in half floats."""
    ops = [bytes([OP[name]]) for name in glir2ll.OPS[:9]]                    # types 1-9: i64 i32 i16 i8 i1 float half void double
    ops += [bytes([OP['VectorType']]) + integer(7) + integer(4),              # 10: <4 x half>
            bytes([OP['StructType']]) + integer(1) + integer(10) + integer(0),  # 11: { <4 x half> }
            bytes([OP['FunctionType']]) + integer(11) + integer(0),           # 12: { <4 x half> } ()
            bytes([OP['AddFunction']]) + text('#main') + integer(12),         # value 1
            bytes([OP['AddFunctionAttr']]) + integer(1) + integer(1),
            bytes([OP['CreateBuilder'], 0]),
            bytes([OP['AppendBasicBlock']]) + integer(1) + text('block'),     # block 1
            bytes([OP['PositionBuilderAtEnd']]) + integer(1),
            bytes([OP['ConstReal']]) + integer(7) + struct.pack('<d', 0.0),   # 2
            bytes([OP['ConstReal']]) + integer(7) + struct.pack('<d', 1.0),   # 3
            bytes([OP['ConstVector']]) + integer(4) + integer(2) + integer(3) + integer(2) + integer(3),  # 4
            bytes([OP['GetUndef']]) + integer(11),                            # 5
            bytes([OP['BuildInsertValue']]) + integer(5) + integer(4) + integer(0),  # 6
            bytes([OP['BuildRet']]) + integer(6),                             # 7
            bytes([OP['DisposeBuilder']]),
            bytes([OP['ConstInt']]) + integer(2) + b'\0' + integer(0),        # 8: i32 0
            # a value index above 0x7f in the long form, a negative constant in the sign-filled form
            bytes([OP['ConstInt']]) + integer(2) + b'\1' + bytes([0x81, 0xfe]),  # 9: i32 -2
            bytes([OP['MDString']]) + text('air.render_target'),              # 10
            bytes([OP['MDNode']]) + integer(3) + integer(10) + integer(8) + integer(8),  # 11
            bytes([OP['MDNode']]) + integer(1) + integer(11),                 # 12
            bytes([OP['MDNode']]) + integer(0),                               # 13
            bytes([OP['MDNode']]) + integer(3) + integer(1) + integer(12) + integer(13),  # 14
            bytes([OP['NamedMetadata']]) + text('air.fragment') + integer(14),
            bytes([OP['MDString']]) + text('OpenGL ES GLSL'),                 # 15
            bytes([OP['ConstInt']]) + integer(2) + b'\0' + integer(1),        # 16
            bytes([OP['MDNode']]) + integer(4) + integer(15) + integer(16) + integer(8) + integer(8),  # 17
            bytes([OP['NamedMetadata']]) + text('air.language_version') + integer(17),
            bytes([OP['MDString']]) + text('air.compile.native_double_disable'),  # 18
            bytes([OP['MDNode']]) + integer(1) + integer(18),                 # 19
            bytes([OP['NamedMetadata']]) + text('air.compile_options') + integer(19)]
    body = b''.join(ops)
    stream = struct.pack('<7I', 3, len(ops), 20, 13, 2, 0, 0) + body
    return struct.pack('<I', len(stream)) + stream


def run(command, **more):
    return subprocess.run(command, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, **more)


def assemble(ll_text, what):
    assembler = shutil.which('llvm-as')
    if not assembler:
        print('glir-check: no llvm-as: %s not assembled' % what)
        return
    result = subprocess.run([assembler, '-o', os.devnull], input=ll_text, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                            text=True)
    if result.returncode:
        sys.exit('glir-check: llvm-as refuses %s:\n%s' % (what, result.stdout))
    print('glir-check: llvm-as takes %s' % what)


def check_reader():
    data = synthetic()
    module = glir2ll.parse(data)
    assert module['read'] == module['size'], 'the stream made here is not read to its end'
    listed = glir2ll.listing(module)
    assert '13 types, 20 values, 2 blocks (header: 13, 20, 2)' in listed, listed.splitlines()[-1]
    ll = glir2ll.to_ll(module)
    for needed in ('define { <4 x half> } @"#main"() nounwind {', 'ret { <4 x half> } %v6', '!air.fragment = !{',
                   '!{!"air.render_target", i32 0, i32 0}', '!"OpenGL ES GLSL"', 'air.compile.native_double_disable'):
        assert needed in ll, 'missing in the text: ' + needed
    assert 'i32 -2' not in ll                                                # the constant is made and not used
    values = [o for _, name, o in module['ops'] if name == 'ConstInt']
    assert values[1][2] == 0xfffffffffffffffe, hex(values[1][2])              # the sign-filled form
    respelled = glir2ll.to_ll(glir2ll.parse(glir2ll.respell(data)))
    assert '!"Metal"' in respelled and 'OpenGL' not in respelled and 'native_double' not in respelled
    assert respelled.count('air.compile.denorms_disable') == 1
    for bad, why in ((data[:20], 'a header'), (data[:-3], 'ends inside'), (data[:4] + b'\4' + data[5:], 'not a recorded')):
        try:
            glir2ll.parse(bad if bad[4:5] == b'\4' else struct.pack('<I', len(bad) - 4) + bad[4:])
        except glir2ll.GLIRError as error:
            assert why in str(error) or 'without its NUL' in str(error), str(error)
        else:
            raise AssertionError('a broken stream was read: ' + why)
    print('glir-check: the reader reads a stream made here (%d operations), respells it and refuses broken ones'
          % len(module['ops']))
    assemble(ll, 'the stream made here')


def merged(vertex_ll, fragment_ll):
    """One module of a vertex and a fragment module's text (the CLI takes one file; the plug-in makes two libraries): the
    fragment's function is "#fmain" and its metadata numbered after the vertex module's."""
    shift = 1 + max(int(n) for n in re.findall(r'^!(\d+) = ', vertex_ll, re.M))
    vertex, fragment = vertex_ll.splitlines(), fragment_ll.splitlines()
    out = [line for line in vertex if not line.startswith('!')]
    # the fragment module's named types and declarations the vertex module lacks
    out += [line for line in fragment if line.startswith(('declare ', '%')) and ' = type ' in line + ' = type ' * line.startswith('declare ')
            and line not in vertex]
    out += [line.replace('@"#main"', '@"#fmain"') for line in fragment
            if line.startswith(('define', '  ', '}')) or (line.endswith(':') and not line.startswith(';'))]
    out += [''] + [line for line in vertex if line.startswith('!')]
    for line in fragment:
        if line.startswith('!') and not line.startswith(('!air.language_version', '!air.compile_options')):
            out.append(re.sub(r'!(\d+)\b', lambda m: '!%d' % (int(m.group(1)) + shift), line).replace('@"#main"', '@"#fmain"'))
    return '\n'.join(out) + '\n'


def compile_pair(cli, profile, ll_text, vertex_format, folder, name):
    path = os.path.join(folder, name + '.ll')
    open(path, 'w').write(ll_text)
    descriptor = os.path.join(folder, 'vertex-descriptor.json')
    open(descriptor, 'w').write('{"layouts":{"0":{"stride":16,"step_function":"PerVertex","step_rate":1}},'
                                '"attributes":{"0":{"format":"%s","offset":0,"buffer_index":0}}}' % vertex_format)
    environment = dict(os.environ, METAL2VULKAN_REPRO_DIR=os.path.join(folder, 'repros'))
    result = run([cli, path, os.path.join(folder, name + '.spv'), '--profile', profile, '--function', '#main', '--fragment',
                  '#fmain', '--vertex-descriptor', descriptor, '--color-format', '0:BGRA8Unorm'], env=environment)
    return result.returncode == 0 and 'PASS' in result.stdout, result.stdout.strip()


def check_dumps(arguments):
    texts = {}
    for stage, path in (('vertex', arguments.vertex), ('fragment', arguments.fragment)):
        data = open(path, 'rb').read()
        module = glir2ll.parse(data)
        assert module['read'] == module['size'], '%s: %d of %d bytes read' % (path, module['read'], module['size'])
        last = glir2ll.listing(module).splitlines()[-1]
        counts = [int(n) for n in re.findall(r'\d+', last)[:6]]
        assert counts[:3] == counts[3:], '%s: the tables differ from the header: %s' % (path, last)
        entry = 'air.' + stage
        assert any(name == 'NamedMetadata' and o[0] == entry for _, name, o in module['ops']), '%s is no %s shader' % (path, stage)
        texts[stage] = (glir2ll.to_ll(module), glir2ll.to_ll(glir2ll.parse(glir2ll.respell(data))))
        print('glir-check: %s: %d operations read to the last byte, tables as the header says' % (path, len(module['ops'])))
        assemble(texts[stage][1], path + ' respelled')
    if not arguments.metal2vulkan:
        return
    if not arguments.profile:
        sys.exit('glir-check: --metal2vulkan needs --profile')
    # the vertex shader's first attribute, by its AIR type name (float2 in GL Probe's triangle)
    found = re.search(r'!"air\.vertex_input".*?!"air\.arg_type_name", !"(\w+)"', texts['vertex'][1])
    vertex_format = {'float': 'Float', 'float2': 'Float2', 'float3': 'Float3', 'float4': 'Float4'}.get(found.group(1) if found else '',
                                                                                                   'Float4')
    with tempfile.TemporaryDirectory(prefix='glir-check-') as folder:
        ok, said = compile_pair(arguments.metal2vulkan, arguments.profile, merged(texts['vertex'][1], texts['fragment'][1]),
                                vertex_format, folder, 'respelled')
        if not ok:
            sys.exit('glir-check: the translator refuses the respelled pair:\n' + said)
        print('glir-check: the translator compiles the respelled pair: ' + said.splitlines()[-1])
        ok, said = compile_pair(arguments.metal2vulkan, arguments.profile, merged(texts['vertex'][0], texts['fragment'][0]),
                                vertex_format, folder, 'as-written')
        if ok or 'air.language_version' not in said:
            sys.exit('glir-check: the pair as the system writes it was expected to be refused at air.language_version:\n' + said)
        print('glir-check: the translator refuses the pair as the system writes it (air.language_version), as the patch says')
        # a uniform read as GLSL's `uniform vec4 c` would be: the second vec4 of the buffer argument (index 12 in GL)
        fragment = texts['fragment'][1]
        store = re.search(r'^  store <4 x half> <[^>]*>, ptr (%v\d+)$', fragment, re.M)
        argument = re.search(r'define [^@]*@"#main"\((ptr addrspace\(2\)) (%a\d+)\)', fragment)
        if store and argument:
            variant = fragment.replace(store.group(0), (
                '  %u = getelementptr <4 x float>, {0} {1}, i32 1\n  %uv = load <4 x float>, {0} %u\n'
                '  %uh = fptrunc <4 x float> %uv to <4 x half>\n  store <4 x half> %uh, ptr {2}').format(
                    argument.group(1), argument.group(2), store.group(1)))
            ok, said = compile_pair(arguments.metal2vulkan, arguments.profile, merged(texts['vertex'][1], variant), vertex_format,
                                    folder, 'uniform')
            if not ok:
                sys.exit('glir-check: the translator refuses a fragment shader that reads its buffer argument:\n' + said)
            print('glir-check: the translator compiles a variant whose fragment reads a uniform through its buffer argument')
        else:
            print('glir-check: the fragment shader is not the constant-colour one: no uniform variant made')


def check_frontend(path):
    compiler = shutil.which('clang++')
    if not compiler:
        print('glir-check: no clang++: the frontend hunk is not parsed')
        return
    source = open(path, encoding='utf-8', errors='replace').read()
    cuts = (("// OneiOS (OpenGL ES programs): iOS's OpenGL ES", '@interface NBDeviceMethods : NSObject\n'),
            ('// OneiOS (OpenGL ES programs, see glProgramFunction)', '// Function stitching (Core Image makes its kernels so'))
    parts = []
    for begin, end in cuts:
        if source.count(begin) != 1 or source.count(end) != 1 or source.index(begin) > source.index(end):
            sys.exit('glir-check: %s does not hold NativeMetal 0015 where it is expected (%r)' % (path, begin))
        parts.append(source[source.index(begin):source.index(end)])
    # the patch's lines inside the encoder's setters, where a pass is begun and where a pipeline is refused: each a block or a
    # pair of lines of its own, parsed here inside stand-in functions with the names those places have
    blocks = re.findall(r'^ \{// OneiOS \(OpenGL ES programs\).*?^ \}\n', source, re.M | re.S)
    lines = re.findall(r'^ \{(?:void|NSUInteger) glProgram\w+\([^;]*;[^;]*glProgram\w+\([^;]*;\}.*\n', source, re.M)
    draws = re.findall(r'^ if\(\(NSUInteger\)t>MTLPrimitiveTypeTriangleStrip\) \{   // OneiOS.*?^ \}\n', source, re.M | re.S)
    answers = re.findall(r'^- \(\w+\)(?:set(?:ViewportTransformEnabled|AlphaTestReferenceValue|PrimitiveRestartEnabled|DepthCleared|StencilCleared)\b'
                         r'|(?:reads|writes)(?:Depth|Stencil) |canGenerateMipmapLevels ).*\n', source, re.M)
    answers += re.findall(r'^- \(void\)setColorResolveTexture:.*?^\}\n', source, re.M | re.S)
    blit = re.findall(r'^- \(void\)copyFromTexture:[^{]*options:\(MTLBlitOption\)options \{\n \(void\)options;\n.*?^\}\n', source, re.M | re.S)
    calls = re.findall(r'^  void glProgram(?:Pass|PipelineRefused)\(.*\n  glProgram.*\n', source, re.M)
    found = (len(blocks), len(lines), len(answers), len(blit), len(calls), len(draws))
    if found != (5, 6, 12, 1, 2, 2):
        sys.exit('glir-check: %s: NativeMetal 0015 outside its section: %r blocks, lines, answers, copies, calls, draws found, (5, 6, 12, 1, 2, 2) expected'
                 % (path, found))
    parts.append('@interface NBRenderEncoder : NSObject\n@end\n@implementation NBRenderEncoder\n%s%s'
                 '- (void)hunks:(MTLViewport)v scissor:(MTLScissorRect)r winding:(MTLWinding)w step:(uint32_t)step surface:(IOSurfaceRef)surface\n'
                 '   texture:(MTLTextureDescriptor *)d out:(NmbTextureDescriptor *)out {\n%s (void)v;(void)r;(void)w;\n}\n'
                 '- (void)draws:(MTLPrimitiveType)t s:(NSUInteger)s n:(NSUInteger)n i:(NSUInteger)i b:(id<MTLBuffer>)b k:(MTLIndexType)k o:(NSUInteger)o\n'
                 '   v:(NSInteger)v bi:(NSUInteger)bi base:(NSUInteger)base {\n%s}\n@end\n'
                 'static void calls(id made,MTLRenderPassDescriptor *d,id t0,MTLRenderPipelineDescriptor *p,NSString *why) {\n%s}\n'
                 'static void lines(NSInvocation *invocation,uint32_t format,bool made,id state,MTLDepthStencilDescriptor *d,NSString *what,MTLTextureType type) {\n%s}\n'
                 % (''.join(answers), ''.join(blit), ''.join(blocks), draws[0].replace('(self,(NSUInteger)t,s,n,i,b)', '(self,(NSUInteger)t,s,n,i,base)') + draws[1],
                    ''.join(calls).replace('glProgramPipelineRefused(d,why)', 'glProgramPipelineRefused(p,why)'), ''.join(lines)))
    with tempfile.TemporaryDirectory(prefix='glir-check-') as folder:
        unit = os.path.join(folder, 'hunk.mm')
        open(unit, 'w').write('#include "glir-frontend-stubs.h"\n%s\n@interface NBDeviceMethods : NSObject\n@end\n'
                              '@implementation NBDeviceMethods\n%s\n@end\n%s' % tuple(parts))
        result = run([compiler, '-fsyntax-only', '-x', 'objective-c++', '-fobjc-runtime=gnustep-2.0', '-fobjc-arc', '-fblocks',
                      '-std=c++17', '-Wall', '-Wextra', '-Werror', '-Wno-unused-function', '-I', HERE, unit])
        if result.returncode:
            sys.exit('glir-check: clang++ refuses the frontend hunk:\n' + result.stdout)
    print('glir-check: clang++ parses the patch\'s Objective-C++ against the stand-in headers (-Wall -Wextra -Werror)')


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('--vertex')
    parser.add_argument('--fragment')
    parser.add_argument('--metal2vulkan')
    parser.add_argument('--profile')
    parser.add_argument('--frontend')
    arguments = parser.parse_args()
    check_reader()
    if bool(arguments.vertex) != bool(arguments.fragment):
        sys.exit('glir-check: --vertex and --fragment go together')
    if arguments.vertex:
        check_dumps(arguments)
    if arguments.frontend:
        check_frontend(arguments.frontend)
    print('glir-check: all checks passed')


if __name__ == '__main__':
    main()
