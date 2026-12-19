import struct, sys
from unicorn import *
from unicorn.arm64_const import *

SO = sys.argv[1] if len(sys.argv)>1 else 'wex/assets/wexguard_v8.so'
data = open(SO,'rb').read()

# ELF parse
e_phoff, = struct.unpack_from('<Q', data, 0x20)
e_phentsize, e_phnum = struct.unpack_from('<HH', data, 0x36)
segs=[]
for i in range(e_phnum):
    off=e_phoff+i*e_phentsize
    p_type,p_flags=struct.unpack_from('<II',data,off)
    p_offset,p_vaddr,p_paddr,p_filesz,p_memsz,p_align=struct.unpack_from('<QQQQQQ',data,off+8)
    if p_type==1: segs.append((p_offset,p_vaddr,p_filesz,p_memsz))
    if p_type==2: dyn=(p_offset,p_vaddr,p_filesz)
print('segs',[(hex(v),hex(m)) for _,v,_,m in segs])

BASE=0x10000000
uc=Uc(UC_ARCH_ARM64, UC_MODE_LITTLE_ENDIAN)
uc.mem_map(BASE, 0x200000)
for off,vaddr,filesz,memsz in segs:
    uc.mem_write(BASE+vaddr, data[off:off+filesz])

# dynamic: symbols + relocations
dyn_off,dyn_va,dyn_sz=dyn
tags={}
for i in range(dyn_sz//16):
    t,v=struct.unpack_from('<qQ',data,dyn_off+i*16)
    tags.setdefault(t,[]).append(v)
    if t==0: break
def va2off(va):
    for off,v,fs,ms in segs:
        if v<=va<v+fs: return off+(va-v)
symtab=va2off(tags[6][0]); strtab=va2off(tags[5][0])
def symname(idx):
    st_name,=struct.unpack_from('<I',data,symtab+idx*24)
    end=data.index(b'\0',strtab+st_name); return data[strtab+st_name:end].decode()
exports={}
# find sym count via hash table nchain
hash_off=va2off(tags[4][0]); nbucket,nchain=struct.unpack_from('<II',data,hash_off)
for i in range(nchain):
    st_name,st_info,st_other,st_shndx,st_value,st_size=struct.unpack_from('<IBBHQQ',data,symtab+i*24)
    if st_value: exports[symname(i)]=st_value
print('exports',exports)

STUB=0x20000000; uc.mem_map(STUB,0x100000)
HEAP=0x30000000; uc.mem_map(HEAP,0x2000000)
heap_ptr=[HEAP]
def malloc(n):
    p=heap_ptr[0]; heap_ptr[0]+=(n+15)&~15; return p
STACK=0x40000000; uc.mem_map(STACK,0x100000)
TLS=0x50000000; uc.mem_map(TLS,0x10000)
uc.mem_write(TLS+0x28, struct.pack('<Q',0x1122334455667788))
try: uc.reg_write(UC_ARM64_REG_TPIDR_EL0, TLS)
except Exception as e: print('tpidr',e)

# libc stubs: each 16 bytes at STUB+i*16, hook by address
libc={}
names=['malloc','free','strlen','strcpy','strdup','strstr','atoi','time','localtime','strftime','__cxa_finalize','__cxa_atexit','__stack_chk_fail']
for i,n in enumerate(names): libc[STUB+i*16]=n
# relocations
rela_list=[(va2off(tags[7][0]),tags[8][0])]
if 23 in tags: rela_list.append((va2off(tags[23][0]),tags[2][0]))
for rela_off,rela_sz in rela_list:
 for i in range(rela_sz//24):
     r_offset,r_info,r_addend=struct.unpack_from('<QQq',data,rela_off+i*24)
     r_type=r_info&0xffffffff; r_sym=r_info>>32
     if r_type==1027: # RELATIVE
         uc.mem_write(BASE+r_offset, struct.pack('<Q',BASE+r_addend))
     elif r_type in (1025,1026): # GLOB_DAT/JUMP_SLOT
         nm=symname(r_sym)
         if nm in names: addr=STUB+names.index(nm)*16
         else:
             st_value,=struct.unpack_from('<Q',data,symtab+r_sym*24+8); addr=BASE+st_value+r_addend
         uc.mem_write(BASE+r_offset, struct.pack('<Q',addr))
     elif r_type==257: # ABS64
         st_value,=struct.unpack_from('<Q',data,symtab+r_sym*24+8)
         uc.mem_write(BASE+r_offset, struct.pack('<Q',BASE+st_value+r_addend))
     else: print('reloc type',r_type)

def read_cstr(addr, maxlen=4096):
    out=b''
    while len(out)<maxlen:
        chunk=uc.mem_read(addr+len(out),64)
        if b'\0' in chunk: out+=chunk[:chunk.index(b'\0')]; break
        out+=chunk
    return out

# JNI fake
JNI=0x60000000; uc.mem_map(JNI,0x100000)
env_ptr=JNI+0x1000; env_table=JNI+0x2000
vm_ptr=JNI+0x3000; vm_table=JNI+0x4000
uc.mem_write(env_ptr, struct.pack('<Q',env_table))
uc.mem_write(vm_ptr, struct.pack('<Q',vm_table))
jni_calls=[]
captured={}
handles={}
next_handle=[0x10000]
def new_handle(desc):
    h=next_handle[0]; next_handle[0]+=0x10; handles[h]=desc; return h
strings={}
byte_arrays={}

# JNIEnv function indices (jni.h order)
JNI_FUNCS={4:'GetVersion',5:'DefineClass',6:'FindClass',7:'FromReflectedMethod',8:'FromReflectedField',9:'ToReflectedMethod',10:'GetSuperclass',11:'IsAssignableFrom',12:'ToReflectedField',13:'Throw',14:'ThrowNew',15:'ExceptionOccurred',16:'ExceptionDescribe',17:'ExceptionClear',18:'FatalError',19:'PushLocalFrame',20:'PopLocalFrame',21:'NewGlobalRef',22:'DeleteGlobalRef',23:'DeleteLocalRef',24:'IsSameObject',25:'NewLocalRef',26:'EnsureLocalCapacity',27:'AllocObject',28:'NewObject',29:'NewObjectV',30:'NewObjectA',31:'GetObjectClass',32:'IsInstanceOf',33:'GetMethodID',34:'CallObjectMethod',35:'CallObjectMethodV',36:'CallObjectMethodA',37:'CallBooleanMethod',38:'CallBooleanMethodV',39:'CallBooleanMethodA',40:'CallByteMethod',41:'CallByteMethodV',42:'CallByteMethodA',43:'CallCharMethod',44:'CallCharMethodV',45:'CallCharMethodA',46:'CallShortMethod',47:'CallShortMethodV',48:'CallShortMethodA',49:'CallIntMethod',50:'CallIntMethodV',51:'CallIntMethodA',52:'CallLongMethod',53:'CallLongMethodV',54:'CallLongMethodA',55:'CallFloatMethod',56:'CallFloatMethodV',57:'CallFloatMethodA',58:'CallDoubleMethod',59:'CallDoubleMethodV',60:'CallDoubleMethodA',61:'CallVoidMethod',62:'CallVoidMethodV',63:'CallVoidMethodA',64:'CallNonvirtualObjectMethod',65:'CallNonvirtualObjectMethodV',66:'CallNonvirtualObjectMethodA',67:'CallNonvirtualBooleanMethod',68:'CallNonvirtualBooleanMethodV',69:'CallNonvirtualBooleanMethodA',70:'CallNonvirtualByteMethod',71:'CallNonvirtualByteMethodV',72:'CallNonvirtualByteMethodA',73:'CallNonvirtualCharMethod',74:'CallNonvirtualCharMethodV',75:'CallNonvirtualCharMethodA',76:'CallNonvirtualShortMethod',77:'CallNonvirtualShortMethodV',78:'CallNonvirtualShortMethodA',79:'CallNonvirtualIntMethod',80:'CallNonvirtualIntMethodV',81:'CallNonvirtualIntMethodA',82:'CallNonvirtualLongMethod',83:'CallNonvirtualLongMethodV',84:'CallNonvirtualLongMethodA',85:'CallNonvirtualFloatMethod',86:'CallNonvirtualFloatMethodV',87:'CallNonvirtualFloatMethodA',88:'CallNonvirtualDoubleMethod',89:'CallNonvirtualDoubleMethodV',90:'CallNonvirtualDoubleMethodA',91:'CallNonvirtualVoidMethod',92:'CallNonvirtualVoidMethodV',93:'CallNonvirtualVoidMethodA',94:'GetFieldID',95:'GetObjectField',96:'GetBooleanField',97:'GetByteField',98:'GetCharField',99:'GetShortField',100:'GetIntField',101:'GetLongField',102:'GetFloatField',103:'GetDoubleField',104:'SetObjectField',105:'SetBooleanField',106:'SetByteField',107:'SetCharField',108:'SetShortField',109:'SetIntField',110:'SetLongField',111:'SetFloatField',112:'SetDoubleField',113:'GetStaticMethodID',114:'CallStaticObjectMethod',115:'CallStaticObjectMethodV',116:'CallStaticObjectMethodA',117:'CallStaticBooleanMethod',118:'CallStaticBooleanMethodV',119:'CallStaticBooleanMethodA',120:'CallStaticByteMethod',121:'CallStaticByteMethodV',122:'CallStaticByteMethodA',123:'CallStaticCharMethod',124:'CallStaticCharMethodV',125:'CallStaticCharMethodA',126:'CallStaticShortMethod',127:'CallStaticShortMethodV',128:'CallStaticShortMethodA',129:'CallStaticIntMethod',130:'CallStaticIntMethodV',131:'CallStaticIntMethodA',132:'CallStaticLongMethod',133:'CallStaticLongMethodV',134:'CallStaticLongMethodA',135:'CallStaticFloatMethod',136:'CallStaticFloatMethodV',137:'CallStaticFloatMethodA',138:'CallStaticDoubleMethod',139:'CallStaticDoubleMethodV',140:'CallStaticDoubleMethodA',141:'CallStaticVoidMethod',142:'CallStaticVoidMethodV',143:'CallStaticVoidMethodA',144:'GetStaticFieldID',145:'GetStaticObjectField',146:'GetStaticBooleanField',147:'GetStaticByteField',148:'GetStaticCharField',149:'GetStaticShortField',150:'GetStaticIntField',151:'GetStaticLongField',152:'GetStaticFloatField',153:'GetStaticDoubleField',154:'SetStaticObjectField',155:'SetStaticBooleanField',156:'SetStaticByteField',157:'SetStaticCharField',158:'SetStaticShortField',159:'SetStaticIntField',160:'SetStaticLongField',161:'SetStaticFloatField',162:'SetStaticDoubleField',163:'NewString',164:'GetStringLength',165:'GetStringChars',166:'ReleaseStringChars',167:'NewStringUTF',168:'GetStringUTFLength',169:'GetStringUTFChars',170:'ReleaseStringUTFChars',171:'GetArrayLength',172:'NewObjectArray',173:'GetObjectArrayElement',174:'SetObjectArrayElement',175:'NewBooleanArray',176:'NewByteArray',177:'NewCharArray',178:'NewShortArray',179:'NewIntArray',180:'NewLongArray',181:'NewFloatArray',182:'NewDoubleArray',183:'GetBooleanArrayElements',184:'GetByteArrayElements',185:'GetCharArrayElements',186:'GetShortArrayElements',187:'GetIntArrayElements',188:'GetLongArrayElements',189:'GetFloatArrayElements',190:'GetDoubleArrayElements',191:'ReleaseBooleanArrayElements',192:'ReleaseByteArrayElements',193:'ReleaseCharArrayElements',194:'ReleaseShortArrayElements',195:'ReleaseIntArrayElements',196:'ReleaseLongArrayElements',197:'ReleaseFloatArrayElements',198:'ReleaseDoubleArrayElements',199:'GetBooleanArrayRegion',200:'GetByteArrayRegion',201:'GetCharArrayRegion',202:'GetShortArrayRegion',203:'GetIntArrayRegion',204:'GetLongArrayRegion',205:'GetFloatArrayRegion',206:'GetDoubleArrayRegion',207:'SetBooleanArrayRegion',208:'SetByteArrayRegion',209:'SetCharArrayRegion',210:'SetShortArrayRegion',211:'SetIntArrayRegion',212:'SetLongArrayRegion',213:'SetFloatArrayRegion',214:'SetDoubleArrayRegion',215:'RegisterNatives',216:'UnregisterNatives',217:'MonitorEnter',218:'MonitorExit',219:'GetJavaVM',220:'GetStringRegion',221:'GetStringUTFRegion',222:'GetPrimitiveArrayCritical',223:'ReleasePrimitiveArrayCritical',224:'GetStringCritical',225:'ReleaseStringCritical',226:'NewWeakGlobalRef',227:'DeleteWeakGlobalRef',228:'ExceptionCheck',229:'NewDirectByteBuffer',230:'GetDirectBufferAddress',231:'GetDirectBufferCapacity',232:'GetObjectRefType'}
VM_FUNCS={3:'DestroyJavaVM',4:'AttachCurrentThread',5:'DetachCurrentThread',6:'GetEnv',7:'AttachCurrentThreadAsDaemon'}
for idx in range(240):
    uc.mem_write(env_table+idx*8, struct.pack('<Q',STUB+0x10000+idx*16))
for idx in range(10):
    uc.mem_write(vm_table+idx*8, struct.pack('<Q',STUB+0x20000+idx*16))

registered=[]
written=[]
def handle_jni(idx, args):
    name=JNI_FUNCS.get(idx,f'jni{idx}')
    a=args
    if name=='FindClass':
        cn=read_cstr(a[1]).decode(errors='replace'); jni_calls.append((name,cn)); return new_handle(('class',cn))
    if name in ('GetMethodID','GetStaticMethodID','GetFieldID','GetStaticFieldID'):
        mn=read_cstr(a[2]).decode(errors='replace'); sig=read_cstr(a[3]).decode(errors='replace')
        jni_calls.append((name,handles.get(a[1]),mn,sig)); return new_handle(('member',mn,sig))
    if name=='RegisterNatives':
        cls=handles.get(a[1]); methods=a[2]; count=a[3]
        for i in range(count):
            nm,sg,fn=struct.unpack('<QQQ',uc.mem_read(methods+i*24,24))
            entry=(cls,read_cstr(nm),read_cstr(sg),fn-BASE)
            registered.append(entry); jni_calls.append(('RegisterNatives',)+entry)
        return 0
    if name=='NewStringUTF':
        s=read_cstr(a[1]); h=new_handle(('jstring',s)); strings[h]=s; jni_calls.append((name,s[:80])); return h
    if name=='GetStringUTFChars':
        s=strings.get(a[1],b''); p=malloc(len(s)+1); uc.mem_write(p,s+b'\0'); return p
    if name=='GetStringUTFLength': return len(strings.get(a[1],b''))
    if name=='NewByteArray':
        h=new_handle(('byte[]',a[1])); byte_arrays[h]=bytearray(a[1]); jni_calls.append((name,a[1])); return h
    if name=='SetByteArrayRegion':
        arr,start,length,buf=a[1],a[2],a[3],a[4]
        content=bytes(uc.mem_read(buf,length))
        if arr in byte_arrays: byte_arrays[arr][start:start+length]=content
        jni_calls.append((name,arr,start,length,content[:16].hex()))
        captured.setdefault(arr,bytearray()); 
        return 0
    if name=='GetByteArrayElements':
        content=bytes(byte_arrays.get(a[1],b'')); p=malloc(len(content)+16); uc.mem_write(p,content); return p
    if name=='GetArrayLength':
        if a[1] in byte_arrays: return len(byte_arrays[a[1]])
        return 0
    if name=='GetJavaVM':
        uc.mem_write(a[1],struct.pack('<Q',vm_ptr)); return 0
    if name in ('CallObjectMethod','CallObjectMethodV','CallObjectMethodA','CallStaticObjectMethod','CallStaticObjectMethodV','CallStaticObjectMethodA','CallNonvirtualObjectMethod'):
        member=handles.get(a[2],())
        mn=member[1] if len(member)>1 else '?'
        # varargs: for V form a[3] is va_list ptr; else a[3],a[4]...
        vargs=[]
        if name.endswith('V'):
            for i in range(6):
                v,=struct.unpack('<Q',uc.mem_read(a[3]+i*8,8)); vargs.append(v)
        elif name.endswith('A'):
            for i in range(6):
                v,=struct.unpack('<Q',uc.mem_read(a[3]+i*8,8)); vargs.append(v)
        else:
            vargs=list(a[3:8])
        jni_calls.append((name,mn,[handles.get(x,x) for x in vargs[:3]]))
        return call_java(mn, a[1], vargs)
    if name in ('CallIntMethod','CallIntMethodV','CallIntMethodA','CallStaticIntMethod','CallStaticIntMethodV','CallLongMethod','CallLongMethodV','CallBooleanMethod','CallBooleanMethodV','CallBooleanMethodA','CallByteMethod','CallByteMethodV'):
        member=handles.get(a[2],()); mn=member[1] if len(member)>1 else '?'
        vargs=list(a[3:8])
        if name.endswith(('V','A')):
            vargs=[struct.unpack('<Q',uc.mem_read(a[3]+i*8,8))[0] for i in range(6)]
        jni_calls.append((name,mn,vargs[:3]))
        r=call_java(mn,a[1],vargs)
        return r if isinstance(r,int) else 0
    if name in ('CallVoidMethod','CallVoidMethodV','CallStaticVoidMethod','CallStaticVoidMethodV'):
        member=handles.get(a[2],()); mn=member[1] if len(member)>1 else '?'
        vargs=list(a[3:8])
        if name.endswith('V'):
            vargs=[struct.unpack('<Q',uc.mem_read(a[3]+i*8,8))[0] for i in range(6)]
        jni_calls.append((name,mn,vargs[:3]))
        if mn=='write' and vargs[0] in byte_arrays:
            off,length=vargs[1],vargs[2]
            chunk=bytes(byte_arrays[vargs[0]][off:off+length])
            written.append(chunk)
            jni_calls.append(('WRITE_CAPTURE',len(chunk),chunk[:16].hex()))
        return 0
    if name in ('NewObject','NewObjectV','NewObjectA','AllocObject','GetObjectField','GetStaticObjectField','NewLocalRef','NewGlobalRef','GetObjectClass'):
        jni_calls.append((name,[handles.get(x,x) for x in a[1:5]])); return new_handle(('object',name))
    if name=='ReleaseByteArrayElements':
        if a[1] in byte_arrays:
            byte_arrays[a[1]][:]=uc.mem_read(a[2],len(byte_arrays[a[1]]))
        return 0
    jni_calls.append((name,a[1:5]))
    return 0


GUARD=open('wex/assets/wexshinidie.guard','rb').read()
stream_pos=[0]
def jstr(s):
    if isinstance(s,str): s=s.encode()
    h=new_handle(('jstring',s)); strings[h]=s; return h
def call_java(mn, obj, vargs):
    if mn=='getAssets': return new_handle(('assets',))
    if mn=='open':
        stream_pos[0]=0; return new_handle(('stream',strings.get(vargs[0],b'')))
    if mn=='read':
        arr=vargs[0]
        if arr in byte_arrays:
            n=min(len(byte_arrays[arr]), len(GUARD)-stream_pos[0])
            if n<=0: return -1
            byte_arrays[arr][:n]=GUARD[stream_pos[0]:stream_pos[0]+n]; stream_pos[0]+=n; return n
        return -1
    if mn in ('getCacheDir','getFilesDir','getDir'): return new_handle(('file','/tmp/cache'))
    if mn=='getAbsolutePath': return jstr('/tmp/cache')
    if mn=='getPath': return jstr('/tmp/cache')
    if mn=='getClassLoader': return new_handle(('classloader',))
    if mn=='getClass': return new_handle(('class','java/lang/Object'))
    if mn=='getName': return jstr('com.github.catvod.spider.DexNative')
    if mn=='getPackageName': return jstr('com.example.app')
    if mn=='loadClass': return new_handle(('class',strings.get(vargs[0],b'')))
    if mn=='available': return len(GUARD)-stream_pos[0]
    if mn=='length': return len(GUARD)
    return new_handle(('object',mn))

import time as timemod
def handle_libc(name,args):
    a=args
    if name=='malloc': return malloc(a[0])
    if name=='free': return 0
    if name=='strlen': return len(read_cstr(a[0]))
    if name=='strcpy':
        s=read_cstr(a[1]); uc.mem_write(a[0],s+b'\0'); return a[0]
    if name=='strdup':
        s=read_cstr(a[0]); p=malloc(len(s)+1); uc.mem_write(p,s+b'\0'); return p
    if name=='strstr':
        hay=read_cstr(a[0]); needle=read_cstr(a[1]); i=hay.find(needle)
        return a[0]+i if i>=0 else 0
    if name=='atoi': return int(read_cstr(a[0]).decode(errors='ignore').strip() or 0)
    if name=='time': return int(timemod.time())
    if name=='localtime':
        p=malloc(64); return p
    if name=='strftime': return 0
    if name=='__stack_chk_fail': raise Exception('stack_chk_fail')
    return 0

RET=STUB+0xf0000
def hook(uc,address,size,user):
    if address==RET: uc.emu_stop(); return
    args=[uc.reg_read(r) for r in (UC_ARM64_REG_X0,UC_ARM64_REG_X1,UC_ARM64_REG_X2,UC_ARM64_REG_X3,UC_ARM64_REG_X4,UC_ARM64_REG_X5,UC_ARM64_REG_X6,UC_ARM64_REG_X7)]
    ret=None
    if address in libc:
        ret=handle_libc(libc[address],args)
    elif STUB+0x10000<=address<STUB+0x10000+240*16:
        ret=handle_jni((address-(STUB+0x10000))//16,args)
    elif STUB+0x20000<=address<STUB+0x20000+10*16:
        idx=(address-(STUB+0x20000))//16; name=VM_FUNCS.get(idx,f'vm{idx}')
        jni_calls.append((name,args[1:4]))
        if name=='GetEnv': uc.mem_write(args[1],struct.pack('<Q',env_ptr)); ret=0
        elif name in ('AttachCurrentThread','AttachCurrentThreadAsDaemon'):
            uc.mem_write(args[1],struct.pack('<Q',env_ptr)); ret=0
        else: ret=0
    if ret is not None:
        uc.reg_write(UC_ARM64_REG_X0,ret & 0xffffffffffffffff)
        uc.reg_write(UC_ARM64_REG_PC, uc.reg_read(UC_ARM64_REG_X30))
last_pcs=[]
uc.hook_add(UC_HOOK_CODE,hook,begin=STUB,end=STUB+0x100000)

def call(fn_off, args):
    uc.reg_write(UC_ARM64_REG_SP, STACK+0xf0000)
    for i,v in enumerate(args): uc.reg_write(UC_ARM64_REG_X0+i, v)
    uc.reg_write(UC_ARM64_REG_X30, RET)
    uc.emu_start(BASE+fn_off, RET, count=5_000_000_000)
    return uc.reg_read(UC_ARM64_REG_X0)

if __name__=='__main__':
    init_fn,=struct.unpack('<Q',uc.mem_read(BASE+0xbce0,8))
    print('init_array fn',hex(init_fn-BASE))
    call(init_fn-BASE,[0,0,0])
    print('init done')
    r=call(exports['JNI_OnLoad'],[vm_ptr,0])
    print('JNI_OnLoad ->',hex(r))
    for c in jni_calls: print(c)
    print('registered:',registered)
    jni_calls.clear()
    fn=dict((n.decode(),f) for _,n,_,f in registered)['getLoader']
    ctx=new_handle(('context',))
    try:
        r=call(fn,[env_ptr,new_handle(('class','DexNative')),ctx])
    except Exception as e:
        print('ERR',e); print('last pcs',[hex(p-BASE) if BASE<=p<BASE+0x200000 else hex(p) for p in last_pcs])
        for c in jni_calls: print(c)
        raise SystemExit
    print('getLoader ->',hex(r),handles.get(r))
    for c in jni_calls: print(c)
    if written:
        blob=b''.join(written); open('written.bin','wb').write(blob)
        print('written total',len(blob),blob[:32])
    for h,arr in byte_arrays.items():
        print('byte[]',hex(h),len(arr),bytes(arr[:16]).hex())
        if len(arr)>1000: open(f'captured-{h:x}.bin','wb').write(bytes(arr))
