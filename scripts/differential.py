"""Independent TDMS compatibility checks; numpy/npTDMS are dev-only."""
from pathlib import Path
import io,json,math,os,struct,subprocess,sys
import numpy as np
from nptdms import TdmsFile,TdmsWriter,RootObject,GroupObject,ChannelObject
ROOT=Path(__file__).resolve().parents[1]
PROGRAM=ROOT/'_build/js/debug/build/cmd/main/main.js'

def call(op,**fields):
    request={'protocol':'moontdms/1','op':op,**fields}
    result=subprocess.run(['node',str(PROGRAM),json.dumps(request,ensure_ascii=True)],cwd=ROOT,capture_output=True,text=True,encoding='utf-8',timeout=30)
    if result.returncode: raise AssertionError(result.stdout+'\n'+result.stderr)
    return json.loads(result.stdout)['result']

def scalar(v):
    if isinstance(v,(bool,np.bool_)):return bool(v)
    if isinstance(v,(int,np.integer)):return str(int(v))
    if isinstance(v,(float,np.floating)):
        v=float(v)
        if math.isnan(v):return 'NaN'
        if math.isinf(v):return 'Infinity' if v>0 else '-Infinity'
        return v
    return str(v)

def compare(blob):
    moon=call('decode',hex=blob.hex())['objects']
    reference=TdmsFile.read(io.BytesIO(blob),raw_timestamps=True)
    channels = {c.path: c for g in reference.groups() for c in g.channels()}
    properties = {'/': reference.properties}
    properties.update({g.path: g.properties for g in reference.groups()})
    properties.update({p: c.properties for p, c in channels.items()})
    paths = {obj['path'] for obj in moon}
    assert len(paths) == len(moon), 'duplicate object path'
    actual_paths = {obj['path'] for obj in moon if obj['type'] is not None}
    assert actual_paths == set(channels), (actual_paths, set(channels))
    # npTDMS can synthesize empty ancestors even if absent on disk.
    required = {p for p, props in properties.items() if props}
    assert required <= paths, ('missing objects with properties', required - paths)
    for obj in moon:
        path = obj['path']
        props = properties[path]
        names = [p['name'] for p in obj['properties']]
        assert len(names) == len(props) and set(names) == set(props), (path, names, set(props))
        for prop in obj['properties']:
            value = props[prop['name']]
            if prop['type']==68:value={'seconds':str(int(value.seconds)),'fractions':str(int(value.second_fractions))}
            else:value=scalar(value)
            assert prop['value']==value,(path,prop,value)
        if path not in channels:
            continue
        expected = channels[path][:]
        if obj['type']==68:
            expected=[{'seconds':str(int(s)),'fractions':str(int(f))} for s,f in zip(expected.seconds,expected.second_fractions)]
        else:expected=[scalar(v) for v in expected]
        assert obj['values']==expected,(path,obj['values'],expected)
    return len(moon)

def assert_encoded(objects, **options):
    blob = bytes.fromhex(call('encode', objects=objects, **options)['hex'])
    actual = call('decode', hex=blob.hex())['objects']
    # The caller supplies only channels in group g. Neither ancestor is optional on disk.
    assert len(actual) == len(objects) + 2
    assert actual[len(objects):] == [dict(path=p, type=None, values=[], properties=[])
                                    for p in ('/', "/'g'")]
    for source, decoded in zip(objects, actual):
        assert source['path'] == decoded['path'] and source['type'] == decoded['type']
        assert source['values'] == decoded['values'], (source, decoded)
        assert source.get('properties', []) == decoded['properties']
    compare(blob)
    return blob

def segment(meta,raw,toc=14,big=False):
    endian='>' if big else '<'
    return b'TDSm'+struct.pack('<I',toc)+struct.pack(endian+'IQQ',4713,len(meta)+len(raw),len(meta))+meta+raw

def text(s,endian='<'):
    b=s.encode('utf-8');return struct.pack(endian+'I',len(b))+b

def standard(kind,values,fmt,big=False,interleaved=False):
    e='>' if big else '<'
    records=[]
    for name in ['a','b']:
        records.append(text("/'g'/'"+name+"'",e)+struct.pack(e+'IIIQI',20,kind,1,len(values),0))
    meta=struct.pack(e+'I',2)+b''.join(records)
    # Identical channels would hide a layout or channel-order error.
    other = values[1:] + values[:1]
    seq = [v for pair in zip(values, other) for v in pair] if interleaved else values + other
    raw=struct.pack(e+fmt*len(seq),*seq)
    return segment(meta,raw,14+(64 if big else 0)+(32 if interleaved else 0),big)

def main():
    if not __debug__:
        raise RuntimeError("Differential tests require Python assertions; disable -O")
    if '--no-build' not in sys.argv:
        subprocess.run(['moon','build','--target','js','--deny-warn'],cwd=ROOT,check=True)
    count=0
    for kind,fmt,values in [(1,'b',[-128,0,127]),(2,'h',[-32768,1,32767]),(3,'i',[-2147483648,0,2147483647]),(4,'q',[-9223372036854775808,3,9223372036854775807]),(5,'B',[0,3,255]),(6,'H',[0,2,65535]),(7,'I',[0,1,4294967295]),(8,'Q',[0,1,18446744073709551615]),(9,'f',[-1.5,0,3.25]),(10,'d',[-1e100,0,1e100]),(33,'B',[0,1,1])]:
        for big in [False,True]:
            for interleaved in [False,True]:
                blob=standard(kind,values,fmt,big,interleaved)
                compare(blob);count+=1
    for dtype in [np.int16,np.uint64,np.float32,np.float64,np.bool_]:
        stream=io.BytesIO()
        with TdmsWriter(stream, version=4713) as writer:
            for i in range(3):
                data=np.array([i,i+1,i+2],dtype=dtype)
                writer.write_segment([RootObject(properties={'title':'measurement'}),GroupObject('g',properties={'source':'DAQ'}),ChannelObject('g','a',data,properties={'unit_string':'V','wf_increment':0.25})])
        compare(stream.getvalue());count+=1
    stream=io.BytesIO()
    with TdmsWriter(stream, version=4713) as writer:
        writer.write_segment([ChannelObject('g','a',np.array(['a','测量','',"a'b"]))])
        writer.write_segment([ChannelObject('g','a',np.array(['尾']))])
    compare(stream.getvalue());count+=1
    # Timestamp endianness is independently packed, including maximum fractions.
    for big in [False,True]:
        e='>' if big else '<'
        meta=struct.pack(e+'I',1)+text("/'g'/'a'",e)+struct.pack(e+'IIIQI',20,68,1,2,0)
        raw=b''.join(struct.pack(e+('qQ' if big else 'Qq'),*( (s,f) if big else (f,s))) for s,f in [(-1,5),(2082844800,2**63)])
        compare(segment(meta,raw,14+(64 if big else 0),big));count+=1
    # Independent reader consumes MoonBit output in both layouts and byte orders.
    objects=[{'path':"/'g'/'a'",'type':4,'values':['-9223372036854775808','9223372036854775807']},
             {'path':"/'g'/'b'",'type':8,'values':['0','18446744073709551615']}]
    for big in [False,True]:
        for interleaved in [False,True]:
            assert_encoded(objects,big_endian=big,interleaved=interleaved);count+=1
    # All writable scalar families plus Unicode/string properties, both endiannesses.
    for kind,values in [(1,['-128','127']),(2,['-32768','32767']),(3,['-2147483648','2147483647']),(4,['-9223372036854775808','9223372036854775807']),(5,['0','255']),(6,['0','65535']),(7,['0','4294967295']),(8,['0','18446744073709551615']),(9,[-1.5,3.25]),(10,['NaN','Infinity','-Infinity']),(32,['',"a'b,\n测量"]),(33,[False,True]),(68,[{'seconds':'-1','fractions':'18446744073709551615'}])]:
        for big in [False,True]:
            objects=[{'path':"/'g'/'a'",'type':kind,'values':values,'properties':[{'name':'unit_string','type':32,'value':'µV'},{'name':'serial','type':8,'value':'18446744073709551615'}]}]
            assert_encoded(objects,big_endian=big);count+=1
    print(json.dumps({'reference' :'npTDMS 1.10.0','cases':count,'status':'pass'}))
if __name__=='__main__':main()
