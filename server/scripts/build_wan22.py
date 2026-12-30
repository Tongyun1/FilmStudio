"""Generate editable ComfyUI workflows from the installed native template and deploy without overwriting."""
from pathlib import Path
import argparse, hashlib, json, os, uuid

ROOT = Path(__file__).resolve().parents[1]
DATA = (ROOT/'data').resolve()
TEMPLATE = next((ROOT/'ComfyUI/.venv/lib').glob('*/site-packages/comfyui_workflow_templates_json/templates/video_wan2_2_5B_ti2v.json'))
OUT = ROOT/'workflows'
PRESETS = [
    ('01 图生视频·快速试片', 768,448,49,16,42,'试片'),
    ('02 图生视频·质量优先', 768,448,65,22,42,'精拍'),
]
PROMPT = ('固定机位，真实野生动物摄影。雪地里，一只红狐狸迅速把头从画面左侧转向镜头，'
          '露出正脸，双眼直视镜头，耳朵轻轻抖动，眨了一下眼睛。身体保持坐姿，'
          '细小的雪花缓缓飘落，背景的树干保持固定。动作连贯自然，毛发细节清晰。')
QUICK_PROMPT = 'A single red fox quickly turns its head from left profile to face the camera directly, then tilts its head curiously. It blinks and its ears twitch. The seated fox keeps its shoulders still. Fine snow falls gently in front of a fixed tree trunk. Locked-off camera, continuous shot, natural wildlife cinematography, realistic detailed fur.'
NEGATIVE = ('静止画面，定格，幻灯片，镜头移动，镜头摇晃，快速变焦，镜头切换，画面闪烁，'
            '变形，重复的头，多余的耳朵，眼睛错位，低清晰度，模糊，过曝，字幕，水印，文字')
IMAGE = 'first-frame.png'
NAMES = {
    37:['unet_name','weight_dtype'],38:['clip_name','type','device'],39:['vae_name'],
    3:['seed',None,'steps','cfg','sampler_name','scheduler','denoise'],48:['shift'],
    6:['text'],7:['text'],8:[],55:['width','height','length','batch_size'],56:['image',None],
    57:['fps','bit_depth','color_space','chroma_subsampling','codec'],
    58:['filename_prefix','format','format.codec','format.codec.encoding'],
}
def build(name,w,h,length,steps,seed,short):
    graph=json.loads(TEMPLATE.read_text())
    graph['id']=str(uuid.uuid5(uuid.NAMESPACE_URL,'filmstudio/wan22/'+name))
    graph['extra']={'ds':{'scale':0.65,'offset':[85,100]}}
    nodes={n['id']:n for n in graph['nodes']}
    folder='电影工坊/Wan22'
    prefix=folder+'/'+short+' %year%%month%%day%_%hour%%minute%%second%'
    note=(f'## {name}\n\n'
          f'**{w} × {h}　·　{length} 帧　·　24 fps　·　{length/24:.2f} 秒**\n\n'
          '1. 在左上方上传首帧。\n'
          '2. 改写绿色框里的主体和动作，再点运行。\n'
          '3. 采样器内可改种子。选择 fixed 可固定种子。\n\n'
          '宽高用 32 的倍数，帧数用 4n+1。图片会居中裁切。\n\n'
          '输出到当前端口的 **电影工坊/Wan22/**，自动编号。')
    # id -> label, position, size, widget values
    layout={
      56:('① 输入图片 · 上传首帧', [20,90],[370,320],[IMAGE,'image']),
      59:('操作说明',[20,480],[370,325],[note]),
      6:('② 动作提示词 · 请按首帧修改',[460,90],[405,155],[QUICK_PROMPT if short=="试片" else PROMPT]),
      7:('负面提示词 · 避免出现的内容',[460,308],[405,115],[NEGATIVE]),
      55:('③ 尺寸与帧数 · 宽 / 高 / 帧数 / 批量',[460,525],[405,185],[w,h,length,1]),
      48:('采样偏移 · shift',[940,90],[320,65],[5 if short=="试片" else 8]),
      3:('④ 采样 · 种子 / 步数 / 引导强度',[940,220],[320,280],[seed,'randomize',steps,5,'uni_pc','simple',1]),
      8:('解码视频帧',[940,580],[320,60],[]),
      57:('⑤ 帧率 · 24 fps',[1330,90],[460,195],[24,'auto','sRGB','420','none']),
      58:('⑥ 保存 MP4 · 当前端口 / 电影工坊 / Wan22',[1330,355],[460,455],[prefix,'mp4','h264','auto']),
      37:('视频模型 · Wan2.2 TI2V 5B',[20,955],[390,88],None),
      38:('文本编码器 · UMT5 XXL',[460,955],[405,118],None),
      39:('视频编码解码器 · Wan2.2 VAE',[940,955],[320,65],None),
    }
    for i,(title,pos,size,widgets) in layout.items():
        n=nodes[i]
        n.update(title=title,pos=pos,size=size,mode=0)
        if widgets is not None: n['widgets_values']=widgets
        if i in [56,55,3,57,58]: n.update(color='#203e52',bgcolor='#172d3b')
    graph['groups']=[dict(id=i,title=t,bounding=box,color=color,font_size=22,flags={}) for i,t,box,color in [
      (1,'首帧与操作说明',[0,10,410,820],'#337e85'),
      (2,'动作与画幅',[440,10,445,820],'#33875f'),
      (3,'单卡采样',[920,10,360,820],'#7260a0'),
      (4,'视频与输出',[1310,10,500,820],'#337e85'),
      (5,'原生模型  ·  两套工作流共用，无需更换',[0,875,1280,235],'#5a677a')]]
    links={l[0]:l for l in graph['links']}
    api={}
    for i,keys in NAMES.items():
        n=nodes[i]
        inputs={k:v for k,v in zip(keys,n['widgets_values'],strict=True) if k}
        for socket in n['inputs']:
            if socket['link'] is not None:
                _,src,slot,dest,idx,kind=links[socket['link']]
                assert dest==i and n['inputs'][idx]['name']==socket['name']
                inputs[socket['name']]=[str(src),slot]
        api[str(i)]={'class_type':n['type'],'inputs':inputs,'_meta':{'title':n['title']}}
    api["58"]["inputs"]["codec"]="auto"  # Hidden legacy widget emitted by frontend 1.62.4.
    return graph,api

def write(path,body):
    path.parent.mkdir(exist_ok=True,parents=True)
    if path.is_symlink(): raise RuntimeError(path)
    if path.exists():
        if path.read_bytes()==body: return
        raise FileExistsError('保留同名文件，请先核对差异 '+str(path))
    with path.open('xb') as f: f.write(body)
    print(hashlib.sha256(body).hexdigest(),path)
def main():
    os.umask(0o077)
    parser=argparse.ArgumentParser()
    parser.add_argument('--install',action='store_true')
    parser.add_argument('--output',type=Path,default=OUT)
    args=parser.parse_args()
    for preset in PRESETS:
        name=preset[0]+'.json'
        ui,api=build(*preset)
        body=(json.dumps(ui,ensure_ascii=False,indent=2)+'\n').encode()
        write(args.output/name,body)
        write(args.output/'api'/name,(json.dumps(api,ensure_ascii=False,indent=2)+'\n').encode())
        if args.install:
            for p in range(8188,8192):
                write(DATA/'user'/str(p)/'default/workflows'/name,body)
if __name__=='__main__': main()
