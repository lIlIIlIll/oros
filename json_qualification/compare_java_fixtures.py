"""Compare the installed typed codec with the actual Fastjson2 and Jackson fixtures."""
import argparse
import hashlib
import json
from pathlib import Path
import re
import subprocess

from installed_probe import InstalledProbe, build, invoke, migrate


JAVA = '''import com.alibaba.fastjson2.JSON;
import com.alibaba.fastjson2.JSONReader;
import com.fasterxml.jackson.databind.ObjectMapper;
import java.lang.reflect.Field;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.Arrays;
import jmh.JacksonBenchJMH;

public class CrossFixture {
    static Object field(Class<?> type, Object instance, String key) throws Exception {
        Field field = type.getDeclaredField(key);
        field.setAccessible(true);
        return field.get(instance);
    }

    public static void main(String[] args) throws Exception {
        String text = (String) field(Fastjson2Bench.class, null, "PERSON_JSON");
        Files.writeString(Path.of("person.json"), text, StandardCharsets.UTF_8);
        var features = (JSONReader.Feature[]) field(Fastjson2Bench.class, null, "READ_FEATURES");
        var jmh = new JacksonBenchJMH();
        jmh.setup();
        byte[] primitive = (byte[]) field(JacksonBenchJMH.class, jmh, "primBytes");
        Files.write(Path.of("primitive.json"), primitive);
        var mapper = new ObjectMapper();
        var primitiveClass = Class.forName("JacksonBench$PrimitiveBean");
        for (int i = 0; i < 64; ++i) {
            var person = JSON.parseObject(text, Fastjson2Bench.Person.class, features);
            var personValues = Arrays.asList(person.id, person.name, person.age, person.tags,
                    person.scores.get("math"), person.scores.get("english"), person.address.street,
                    person.address.zipcode, person.nick == null);
            System.out.println(JSON.toJSONString(personValues));
            long fromJmh = jmh.t9_1_2_primitiveDeserialize();
            var decoded = mapper.readValue(primitive, primitiveClass);
            if (fromJmh != (long) field(primitiveClass, decoded, "i64")) throw new AssertionError("primitive id");
            var primitiveValues = Arrays.asList(field(primitiveClass, decoded, "i8"), field(primitiveClass, decoded, "i16"),
                    field(primitiveClass, decoded, "i32"), fromJmh, field(primitiveClass, decoded, "f64"),
                    field(primitiveClass, decoded, "flag"), field(primitiveClass, decoded, "text"));
            System.out.println(JSON.toJSONString(primitiveValues));
        }
    }
}
'''

CANGJIE = '''package qualification_jvm_parity

import oros.json.*
import oros_json_macros.*
import std.env.getCommandLine
import std.fs.File

@JsonCodec
class PrimitiveProbe {
    public let i8: Int8
    public let i16: Int16
    public let i32: Int32
    public let i64: Int64
    public let f64: Float64
    public let flag: Bool
    public let text: String

    public init(i8: Int8, i16: Int16, i32: Int32, i64: Int64, f64: Float64, flag: Bool, text: String) {
        this.i8 = i8
        this.i16 = i16
        this.i32 = i32
        this.i64 = i64
        this.f64 = f64
        this.flag = flag
        this.text = text
    }
}

main(): Unit {
    let args = getCommandLine()
    let person = String.fromUtf8(File.readFrom(args[1]))
    let primitive = File.readFrom(args[2])
    for (_ in 0..64) {
        let value = Json.fromJson(person, codec: PersonJson)
        println(@Json([$(value.id), $(value.name), $(value.age), $(value.tags),
            $(value.scores["math"]), $(value.scores["english"]), $(value.address.street),
            $(value.address.zipcode), $(value.nick.isNone())]).toJson())
        let number = Json.fromJson(primitive, codec: PrimitiveProbeJson)
        println(@Json([$(number.i8), $(number.i16), $(number.i32), $(number.i64), $(number.f64),
            $(number.flag), $(number.text)]).toJson())
    }
}
'''


def main():
    cli = argparse.ArgumentParser(description=__doc__)
    for name in ('runtime', 'jars', 'combined', 'install', 'work'):
        cli.add_argument(name, type=Path)
    args = cli.parse_args()
    installed = InstalledProbe(args.combined, args.install, args.work)
    java = installed.work / 'java'
    java.mkdir()
    source = java / 'CrossFixture.java'
    source.write_text(JAVA)
    runtime = args.runtime.resolve()
    java_sources = (runtime / 'benchmarks/java_fastjson2/Fastjson2Bench.java',
                    *(runtime / 'benchmarks/t9-ports/jackson').glob('*.java'))
    jars = sorted(args.jars.resolve().glob('*.jar'))
    if len(jars) != 8:
        raise ValueError('supply the pinned Fastjson2/Jackson/JMH jars without unrelated entries')
    cp = ':'.join(map(str, jars))
    subprocess.run(('javac', '-encoding', 'UTF-8', '-proc:none', '-cp', cp, '-d', str(java),
                    *map(str, java_sources), str(source)), cwd=java, check=True, timeout=30)
    observed = subprocess.run(('java', '-cp', f'{java}:{cp}', 'CrossFixture'), cwd=java,
                              capture_output=True, check=True, timeout=15)
    (java / 'fixtures.stdout').write_bytes(observed.stdout)
    (java / 'fixtures.stderr').write_bytes(observed.stderr)
    warning = rb'WARNING: A terminally deprecated method in sun\.misc\.Unsafe has been called\n' \
        rb'WARNING: sun\.misc\.Unsafe::arrayBaseOffset has been called by com\.alibaba\.fastjson2\.util\.JDKUtils \(file:[^\n]+/fastjson2-2\.0\.52\.jar\)\n' \
        rb'WARNING: Please consider reporting this to the maintainers of class com\.alibaba\.fastjson2\.util\.JDKUtils\n' \
        rb'WARNING: sun\.misc\.Unsafe::arrayBaseOffset will be removed in a future release\n'
    cangjie = installed.project('qualification_jvm_parity', {'main.cj': migrate(CANGJIE), 'fixtures.cj': migrate(
                                (runtime / 'packages/person_hotpath_probe/src/fixtures.cj').read_text(),
                                'qualification_jvm_parity')}, ('macros',))
    files = [java / 'person.json', java / 'primitive.json']
    result = invoke(cangjie, 'fixtures', (build(cangjie), *files))
    if result.returncode or result.stderr or (observed.stderr and not re.fullmatch(warning, observed.stderr)):
        raise ValueError('one of the fixture probes reported a runtime failure')
    left, right = (list(map(json.loads, out.splitlines())) for out in (observed.stdout, result.stdout))
    if len(left) != 128 or left != right or not all(row == left[index % 2] for index, row in enumerate(left)):
        raise ValueError('JVM and installed Oros returned different fixed-work values')
    digest = lambda data: hashlib.sha256(data).hexdigest()
    report = {'inputs': {p.name: digest(p.read_bytes()) for p in files},
              'jars': {p.name: digest(p.read_bytes()) for p in jars},
              'sources': {p.relative_to(runtime).as_posix(): digest(p.read_bytes()) for p in java_sources},
              'operations_per_fixture': 64, 'jdk_fastjson2_deprecation_warning': bool(observed.stderr),
              'value_digest': digest(json.dumps(left, ensure_ascii=False).encode())}
    (installed.work / 'java-parity.json').write_text(json.dumps(report, indent=2) + '\n')
    print('PASS Fastjson2 person and Jackson direct/JMH primitive, 64 field-checked values per fixture')


if __name__ == '__main__':
    raise SystemExit(main())
