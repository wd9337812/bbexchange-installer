#!/usr/bin/env python3
"""Read-only by default. Only release tags from the two official tenant images are eligible."""
import argparse
import datetime as dt
import fcntl
import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
DATA = ROOT / 'apps/backend/data'
REPOS = {name: 'ghcr.io/wd9337812/bbexchange-' + name for name in ('api', 'worker')}
TAG = re.compile(r'sha-[0-9a-f]{10,40}')
DIGEST = re.compile(r'sha256:[0-9a-f]{64}')
DAY = 86400


def docker(*args):
    return subprocess.run(['docker', *args], text=True, stdout=subprocess.PIPE,
                          stderr=subprocess.PIPE, check=True, timeout=75).stdout.strip()


def lines(*args):
    return docker(*args).splitlines()


def tagged(value):
    if not TAG.fullmatch(value):
        raise ValueError('missing or ambiguous version pointer')
    return value


def plan(now=None):
    now = now or time.time()
    pointers = {}
    for name in ('current_verified_image_tag', 'previous_verified_image_tag', 'last_good_image_tag', 'update_attempt'):
        path = DATA / (name + '.txt')
        if path.is_symlink():
            raise ValueError('unsafe version pointer')
        pointers[name] = tagged(path.read_text().strip())
    env = (ROOT / '.env.prod').read_text().splitlines()
    versions = [s[10:].strip().strip('"\'') for s in env if s.startswith('IMAGE_TAG=')]
    if len(versions) != 1:
        raise ValueError('missing or duplicated IMAGE_TAG')
    pointers['configured'] = tagged(versions[0])
    for var, expected in [('API_IMAGE', 'bbexchange-api'), ('WORKER_IMAGE', 'bbexchange-worker'),
                          ('IMAGE_REGISTRY', 'ghcr.io/wd9337812')]:
        if any(s.startswith(var + '=') and s.split('=', 1)[1].strip().strip('"\'') not in ('',expected) for s in env):
            raise ValueError('custom registry is not eligible')
    live = {}
    for name in REPOS:
        record = docker('inspect', '--format', '{{.Image}} {{.State.Running}}', 'bbexchange-' + name).split()
        if len(record)!=2 or record[1]!='true' or not DIGEST.fullmatch(record[0]):
            raise ValueError('application services are not ready')
        live[name]=record[0]
    ids=lines('ps','-aq','--no-trunc')
    if len(ids)<2:
        raise ValueError('missing container references')
    used=set(lines('inspect','--format','{{.Image}}',*ids))
    images={}
    for name, repo in REPOS.items():
        refs=sorted(set(lines('image','ls',repo,'--format','{{.Repository}}:{{.Tag}}')))
        for ref in refs:
            if not ref.startswith(repo+':') or not TAG.fullmatch(ref[len(repo)+1:]):
                continue
            tag=ref[len(repo)+1:]
            item=json.loads(docker('image','inspect',ref,'--format',
                '[{{json .Id}},{{json .RepoTags}},{{json .RepoDigests}},{{json .Created}},{{json .Size}}]'))
            ident,aliases,digests,created,size=item
            if not DIGEST.fullmatch(ident) or not aliases or ref not in aliases:
                raise ValueError('ambiguous local image metadata')
            proof=[v for v in (digests or []) if v.startswith(repo+'@') and DIGEST.fullmatch(v.split('@')[1])]
            stamp=dt.datetime.fromisoformat(re.sub(r'\.\d+', '', created).replace('Z','+00:00')).timestamp()
            images.setdefault(tag,{})[name]={'ref':ref,'id':ident,'created':int(stamp),'size':size,
                'digests':sorted(proof),'protected':ident in used or len(aliases)!=1 or not proof or len(proof)!=len(digests or [])}
    return choose(images,pointers,live,now)


def choose(images,pointers,live,now):
    keep=set(pointers.values())
    complete={t for t,pair in images.items() if set(pair)==set(REPOS)}
    if not keep<=complete:
        raise ValueError('rollback images missing, refusing cleanup')
    current=pointers['current_verified_image_tag']
    if current!=pointers['configured'] or any(images[current][n]['id']!=v for n,v in live.items()):
        raise ValueError('running and verified versions disagree')
    for tag in sorted(complete,key=lambda t:(max(v['created'] for v in images[t].values()),t),reverse=True)[:3]:
        keep.add(tag)
    candidates=[]
    for tag,pair in sorted(images.items()):
        if tag not in complete or any(v['protected'] or now-v['created']<7*DAY for v in pair.values()):
            keep.add(tag)
        if tag not in keep:
            candidates.extend(pair[n] for n in sorted(pair))
    return {'protected':sorted(keep),'pointers':pointers,'live':live,'candidates':candidates}


def signature(obj):
    return hashlib.sha256(json.dumps(obj,sort_keys=True,separators=(',',':')).encode()).hexdigest()


def main():
    parser=argparse.ArgumentParser()
    parser.add_argument('mode',choices=['preview','apply','after-ready'])
    parser.add_argument('approval',nargs='?')
    args=parser.parse_args()
    os.umask(0o077)
    if args.mode=='after-ready' and os.environ.get('BBX_AUTO_RETIRE')!='1':
        raise ValueError('automatic retirement is disabled')
    fd=os.open(ROOT/'.bb-update.lock',os.O_RDWR|os.O_CREAT|os.O_NOFOLLOW,0o600)
    fcntl.flock(fd,fcntl.LOCK_EX|fcntl.LOCK_NB)
    root=docker('info','--format','{{.DockerRootDir}}')
    before=shutil.disk_usage(root).free
    report=plan()
    key=signature(report)
    print(json.dumps(report,ensure_ascii=False,indent=2))
    print('PREVIEW_SHA256='+key)
    print('candidate_tags='+str(len(report['candidates']))+' nominal_bytes_including_shared_layers='+
          str(sum(v['size'] for v in report['candidates'])))
    if args.mode=='preview':
        return
    if args.mode=='apply' and key!=args.approval:
        raise ValueError('preview mismatch, run preview again')
    if args.mode=='after-ready' and args.approval!=report['pointers']['current_verified_image_tag']:
        raise ValueError('changed release, skipping')
    if signature(plan())!=key:
        raise ValueError('image inventory changed')
    for item in report['candidates']:
        ref=item['ref']
        observed=docker('image','inspect','--format','{{.Id}}',ref)
        refs=lines('ps','-aq','--no-trunc')
        if observed!=item['id'] or not refs or observed in lines('inspect','--format','{{.Image}}',*refs):
            raise ValueError('image now referenced, stopping')
        docker('image','rm',ref)
        print('retired '+ref,flush=True)
    if plan()['live']!=report['live']:
        raise ValueError('service state changed')
    print('free_delta_bytes='+str(shutil.disk_usage(root).free-before))


if __name__=='__main__':
    try:
        main()
    except Exception as exc:
        print('storage stopped: '+(str(exc) if isinstance(exc,ValueError) else type(exc).__name__),file=sys.stderr)
        sys.exit(2)
