"""Cross-segment measurement regressions. Build the JS CLI before running."""
import csv
import io
import struct

from daqmx_differential import call, fixture, linear, props, ref, reject, segment, text


GROUP = "/'acq'"
X = GROUP + "/'x'"
D = GROUP + "/'d'"
RAW = ['1', '2', '3']
PHYSICAL = [3., 5., 7.]
ORDINARY = {'NI_Scale[0]_Scale_Type': 'Linear', 'NI_Scale[0]_Linear_Slope': 2.,
            'NI_Scale[0]_Linear_Y_Intercept': 1.}


def values(result, path):
    return next(o['values'] for o in result['objects'] if o['path'] == path)


def parent(path, rules):
    metadata = struct.pack('<I', 1) + text(path, '<') + struct.pack('<I', 0xffffffff)
    return segment(metadata + props(rules, '<'), b'', toc=6)


def ordinary(rules):
    metadata = struct.pack('<I', 1) + text(X, '<') + struct.pack('<IIIQ', 20, 2, 1, 3)
    return segment(metadata + props(rules, '<'), struct.pack('<hhh', 1, 2, 3), toc=14)


def daq(big=False, samples=(1, 2, 3), rules=None):
    if rules is None:
        rules = linear(2., 1.)
    raw = struct.pack(('>' if big else '<') + 'h' * len(samples), *samples)
    return fixture([('d', [(3, 0, 0, 0)], rules)], [raw], [2], count=len(samples), big=big)


def inheritance():
    for path in (GROUP, '/'):
        for explicit in (False, True):
            for is_daq in (False, True):
                rules = linear(2., 1.) if is_daq else dict(ORDINARY, NI_Number_Of_Scales=1)
                if not explicit:
                    del rules['NI_Number_Of_Scales']
                blob = parent(path, rules) + (daq(rules={}) if is_daq else ordinary({}))
                name = 'd' if is_daq else 'x'
                assert list(ref(blob)['acq'][name][:]) == PHYSICAL
                out = bytes.fromhex(call('physical', blob)['hex'])
                assert list(ref(out)['acq'][name][:]) == PHYSICAL
                assert values(call('physical', out), D if is_daq else X) == PHYSICAL
        # A DAQmx channel with its own graph and a raw ordinary sibling.
        mixed = parent(path, ORDINARY) + ordinary({}) + daq()
        out = bytes.fromhex(call('select', mixed, paths=[X, D])['hex'])
        assert values(call('decode', out), X) == RAW
        assert values(call('physical', out), X) == PHYSICAL
        reopened = ref(out)['acq']
        assert list(reopened['d'][:]) == list(reopened['x'][:]) == PHYSICAL


def inherited_selection():
    # The local properties do not define a graph. They must not become
    # input edges or override the size of a graph moved from a parent.
    graph = dict(ORDINARY, **{'NI_Scale[1]_Scale_Type': 'Linear',
                             'NI_Scale[1]_Linear_Slope': 10.,
                             'NI_Scale[1]_Linear_Y_Intercept': 0.})
    edge = 'NI_Scale[1]_Linear_Input_Source'
    for owner in (GROUP, '/'):
        for big in (False, True):
            for stale in ({edge: 0}, {edge: 1}, {'NI_Number_Of_Scales': 0}, {}):
                blob = parent(owner, graph) + ordinary(dict(stale, unit_string='mV')) + daq(big)
                assert values(call('physical', blob), X) == [10., 20., 30.]
                cut = bytes.fromhex(call('select', blob, paths=[X], start=1, end=3, big_endian=big)['hex'])
                assert values(call('decode', cut), X) == RAW[1:]
                actual = values(call('physical', cut), X)
                assert actual == [20., 30.], (owner, big, stale, actual)
                channel = ref(cut)['acq']['x']
                assert list(channel[:]) == [20., 30.]
                assert channel.properties['unit_string'] == 'mV'


def scaled_siblings():
    # Build independent bytes: a marked channel and an unmarked sibling share
    # a parent. A reader that falls back to that parent must not rescale x.
    for big in (False, True):
        e = '>' if big else '<'
        for owner in (GROUP, '/'):
            meta = struct.pack(e + 'I', 4)
            for path in ('/', GROUP):
                meta += text(path, e) + struct.pack(e + 'I', 0xffffffff)
                meta += props(ORDINARY if path == owner else {}, e)
            for path, rules in ((X, {'NI_Scaling_Status': 'scaled'}), (D, {'NI_Number_Of_Scales': 0})):
                meta += text(path, e) + struct.pack(e + 'IIIQ', 20, 2, 1, 3)
                meta += props(dict(rules, unit_string='V'), e)
            blob = segment(meta, struct.pack(e + '6h', 3, 5, 7, 1, 2, 3), big, toc=14)
            for op in ('select', 'crop_raw'):
                out = bytes.fromhex(call(op, blob, paths=[X, D], start=1, end=3, big_endian=big)['hex'])
                channels = ref(out)['acq']
                assert list(channels['x'][:]) == list(channels['d'][:]) == [5, 7]
                assert list(channels['d'].raw_data) == [2, 3]
                assert channels['d'].properties['unit_string'] == 'V'
                physical = call('physical', out)
                assert list(map(float, values(physical, X))) == values(physical, D) == [5, 7]


def numeric_scale_properties():
    # Boolean samples are valid; Boolean graph parameters are not numbers.
    for key in ('NI_Number_Of_Scales', 'NI_Scale[0]_Linear_Slope',
                'NI_Scale[0]_Linear_Y_Intercept', 'NI_Scale[0]_Linear_Input_Source'):
        rules = {k: v for k, v in ORDINARY.items() if k != key}
        metadata = struct.pack('<I', 1) + text(X, '<') + struct.pack('<IIIQ', 20, 2, 1, 3)
        metadata += struct.pack('<I', len(rules) + 1) + props(rules, '<')[4:]
        metadata += text(key, '<') + struct.pack('<IB', 33, 1)
        blob = segment(metadata, struct.pack('<hhh', 1, 2, 3), toc=14)
        assert values(call('decode', blob), X) == RAW
        reject('physical', blob)


def default_read():
    for rules in (ORDINARY, {'NI_Scale[0]_Scale_Type': 'Thermocouple'}):
        for blob in (ordinary(rules) + daq(), daq() + ordinary(rules)):
            decoded = call('decode', blob)
            assert values(decoded, X) == RAW and values(decoded, D) == PHYSICAL
            cropped = call('select', blob, paths=[X], start=1, end=3)
            assert values(call('decode', bytes.fromhex(cropped['hex'])), X) == RAW[1:]
            rows = list(csv.reader(io.StringIO(call('csv', blob)['csv'])))
            assert [row[3] for row in rows if row[:2] == ['acq', 'x']] == RAW, rows
            if rules == ORDINARY:
                assert values(call('physical', blob), X) == PHYSICAL
            else:
                reject('physical', blob)


def segment_transitions():
    for first in (False, True):
        for second in (False, True):
            raw = struct.pack(('>' if second else '<') + 'hhh', 4, 5, 6)
            for tail in (daq(second, (4, 5, 6)), segment(b'', raw, second, 136)):
                blob = daq(first) + tail
                if first != second:
                    reject('raw', blob)
                else:
                    assert call('raw', blob)['daqmx'][0]['scalers'][0]['values'] == RAW + ['4', '5', '6']
    empty = daq(samples=(), rules={}) + daq()
    assert values(call('physical', empty), D) == list(ref(empty)['acq']['d'][:]) == PHYSICAL
    reject('raw', daq(samples=(1,), rules={}) + daq())
    # A shared buffer has one row count, even when one record specifies zero.
    shared = fixture([('x', [(3, 0, 0, 0)], {}), ('d', [(3, 0, 2, 0)], {})],
                     [struct.pack('<hhhh', 1, 2, 3, 4)], [4], count=2)
    assert len(call('raw', shared)['daqmx']) == 2
    for path in (X, D):
        data = bytearray(shared)
        index = data.index(text(path, '<'), 28) + len(text(path, '<'))
        struct.pack_into('<Q', data, index + 12, 0)
        reject('raw', data)


def unused_buffer_widths():
    for big in (False, True):
        e = '>' if big else '<'
        samples = [111, 222, 333, -6, 10, 27]
        for index in (0, 1):
            record = ('d', [(3, index, 0, 0)], linear())
            for n in (3, 6):
                raw = struct.pack(e + 'h' * n, *samples[:n])
                blob = fixture([record], [raw], [2, 2], count=3, big=big)
                expected = ref(blob)['acq']['d'].raw_scaler_data[0].tolist()
                assert expected == samples[:n]
                actual = call('raw', blob)['daqmx'][0]['scalers'][0]['values']
                assert actual == list(map(str, expected)), (index, big, n, actual)
                reject('raw', fixture([record], [raw[:-2]], [2, 2], count=3, big=big))


def metadata_only_indexes():
    for big in (False, True):
        e = '>' if big else '<'
        for typed in (False, True):
            record = ('d', [(3, 0, 0, 0)], {}, 2) if typed else ('d', [(3, 0, 0, 0)], linear())
            data = fixture([record], [b''], [2], count=2, big=big)
            header = data[:4] + struct.pack('<I', 134 + (64 if big else 0)) + data[8:]
            cut = bytes.fromhex(call('crop_raw', header, paths=[D], start=0, end=0)['hex'])
            for src in (header, cut):
                c = ref(src)['acq']['d']
                raw = c.raw_data if typed else c.raw_scaler_data[0]
                assert len(raw) == 0 and raw.dtype.kind == 'i' and raw.dtype.itemsize == 2
                stream = call('raw', src)['daqmx'][0]['scalers'][0]
                assert stream['values'] == [] and stream['type'] == 2
                assert values(call('decode', src), D) == []
            tail = segment(b'', struct.pack(e+'hh', -7, 12), big, 136)
            assert call('raw', header + tail)['daqmx'][0]['scalers'][0]['values'] == ['-7', '12']
            changed = fixture([('d', [(5, 0, 0, 0)], {}, 3)], [struct.pack(e+'ii', 1, 2)],
                              [4], count=2, big=big)
            reject('raw', header + changed)


def metadata_edges():
    for big in (False, True):
        e = '>' if big else '<'
        for key, status, path in (('NI_Scaling_Status', 'scaled\0', X),
                                  ('NI_Scaling_Status\0', 'scaled', X + '\0')):
            rules = {**ORDINARY, key: status}
            def payload(properties):
                meta = struct.pack(e+'I', 1) + text(path, e) + struct.pack(e+'IIIQ', 20, 2, 1, 3)
                return segment(meta + props(properties, e), struct.pack(e+'3h', 1, 2, 3), big, 14)
            assert values(call('physical', payload(rules)), X) == RAW
            reject('decode', payload({**rules, 'NI_Scaling_Status\0': 'scaled', 'NI_Scaling_Status': 'scaled'}))
        folders = b''.join(text(p, e) + struct.pack(e+'II', 0xffffffff, 0) for p in (GROUP, GROUP+'\0'))
        reject('decode', segment(struct.pack(e+'I', 2) + folders, b'', big, 6))
        source = daq(big, rules=dict(linear(2., 1.), wf_samples=3))
        for op in ('crop_raw', 'select'):
            for start, end in [(0, 2), (1, 3), (2, 2)]:
                out = call(op, source, paths=[D], start=start, end=end)
                c = ref(bytes.fromhex(out['hex']))['acq']['d']
                assert c.properties['wf_samples'] == len(c) == end-start
                assert list(c[:]) == PHYSICAL[start:end]


if __name__ == '__main__':
    inheritance()
    inherited_selection()
    scaled_siblings()
    numeric_scale_properties()
    default_read()
    segment_transitions()
    unused_buffer_widths()
    metadata_only_indexes()
    metadata_edges()
    print('PASS metadata regressions: NUL, duplicate names and paths, raw and physical waveform counts')
    print('PASS measurement regressions: inherited graphs, scaled siblings, numeric properties, mixed reads, empty headers, endian, shared and unused buffers')
