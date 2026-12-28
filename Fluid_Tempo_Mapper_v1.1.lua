-- Fluid Tempo Mapper v1.1.3 | REAPER Lua | no dependencies
-- v1.1: whole-song beat tracking; faster background HPSS; drum stem as guide.
-- v1.1.1: fixed HPSS failing with 'attempt to compare number with nil'.
-- v1.1.2: dotted (3-3-2) rhythms no longer read as four thirds of the real BPM.
-- v1.1.3: stretch stems whose length or loop setting differs from the analysed item.
-- Fixed tempo estimation using multiband onset autocorrelation.
local r = reaper
local item = r.GetSelectedMediaItem(0,0)
if not item or r.CountSelectedMediaItems(0) ~= 1 then r.MB('Select exactly one audio item.','Fluid Tempo Mapper',0) return end
local take = r.GetActiveTake(item)
if not take or r.TakeIsMIDI(take) then r.MB('Select an audio take.','Fluid Tempo Mapper',0) return end
local pos = r.GetMediaItemInfo_Value(item,'D_POSITION')
local len = r.GetMediaItemInfo_Value(item,'D_LENGTH')
local rate = r.GetMediaItemTakeInfo_Value(take,'D_PLAYRATE')
local sr, hop, chunk = 12000,120,12000
local acc = r.CreateTakeAudioAccessor(take)
if not acc then return end
local accessorStart = r.GetAudioAccessorStartTime(acc)
local accessorEnd = r.GetAudioAccessorEndTime(acc)
local start = pos
local duration = math.min(len,accessorEnd-accessorStart)
local fixedDuration = math.min(180,duration)
local fixedFrames = math.floor(math.floor(fixedDuration*sr)/hop)
if duration < 8 then r.DestroyAudioAccessor(acc) r.MB('Select at least 8 seconds of audio; 30 seconds or more is preferable.','Fluid Tempo Mapper',0) return end
local buf = r.new_array(chunk*2)
local env, prev, lp, mid, sums, count = {},{0,0,0},{0,0},{0,0},{0,0,0},0
local peaks, peak = {}, 0
local fullEnv, drumEnv, slow = {}, {}, {0,0,0}
local focus = 0
local offset, closed, status, bpm, alternatives = 0,false,'Analysing...',nil,{}
local job -- background percussive analysis: {step,acc,value,mode,progress}
local function cancelJob()
  if job and job.acc then r.DestroyAudioAccessor(job.acc) end
  job=nil
end
local function release() cancelJob(); if acc then r.DestroyAudioAccessor(acc) acc=nil end end
r.atexit(release)
local function consume(n)
  buf.clear()
  local ok = r.GetAudioAccessorSamples(acc,sr,2,accessorStart+offset/sr,n,buf)
  if ok < 0 then error('Audio accessor read failed') end
  for i=0,n-1 do
    for c=1,2 do
      local x=buf[i*2+c] or 0
      peak=math.max(peak,math.abs(x))
      lp[c]=lp[c]+0.075*(x-lp[c]); mid[c]=mid[c]+0.45*(x-mid[c])
      sums[1]=sums[1]+lp[c]^2; sums[2]=sums[2]+(mid[c]-lp[c])^2; sums[3]=sums[3]+(x-mid[c])^2
    end
    count=count+1
    if count==hop then
      local v,d=0,0
      for b=1,3 do
        local e=math.log(1+1000*math.sqrt(sums[b]/(2*hop)))
        local rise=math.max(0,e-prev[b])
        v=v+rise*({1.5,1,0.7})[b]
        -- Prefer sharp attacks over sustained band energy; causal baseline.
        local contrast=math.max(0,e-slow[b])
        d=d+rise*math.min(1,contrast/0.8)*({1.8,0.65,1.2})[b]
        slow[b]=slow[b]+0.08*(e-slow[b]); prev[b]=e; sums[b]=0
      end
      env[#env+1]=v; fullEnv[#fullEnv+1]=v; drumEnv[#drumEnv+1]=d; peaks[#peaks+1]=peak; peak=0; count=0
    end
  end
  offset=offset+n
end
local tempoNote
local function estimate()
  local n=math.min(#env,fixedFrames); local mean=0
  for i=1,n do mean=mean+env[i] end; mean=mean/n
  if mean<0.0001 then error('Not enough rhythmic audio detected.') end
  local a={}; for i=1,n do a[i]=env[i]-mean end
  local ac={}
  for lag=1,300 do
    local xy,xx,yy=0,0,0
    for i=lag+1,n do local x,y=a[i],a[i-lag]; xy=xy+x*y; xx=xx+x*x; yy=yy+y*y end
    ac[lag]=xy/math.sqrt(math.max(1e-20,xx*yy))
  end
  local function at(x) local k=math.floor(x); local f=x-k; return (ac[k] or 0)*(1-f)+(ac[k+1] or 0)*f end
  -- Find local peaks, rather than multiple samples of the same peak.
  local function score(b)
    local l=6000/b
    return at(l)+0.55*at(2*l)+0.25*at(3*l)+0.12*at(l/2)
  end
  local candidates={}
  for j=600,2000 do
    local b=j/10; local v=score(b)
    if (j==600 or v>=score(b-0.1)) and (j==2000 or v>score(b+0.1)) then
      candidates[#candidates+1]={b=b,s=v}
    end
  end
  table.sort(candidates,function(x,y) return x.s>y.s end)
  -- Fold onset energy onto a four-beat grid. Linear interpolation reduces
  -- frame quantisation. Search for long-term phase coherence at beat and
  -- subdivision frequencies, allowing syncopated accents.
  local events={}
  for i=2,n-1 do
    if env[i]>=env[i-1] and env[i]>env[i+1] and env[i]>mean*0.35 then
      local den=env[i-1]-2*env[i]+env[i+1]
      local d=den<0 and 0.5*(env[i-1]-env[i+1])/den or 0
      events[#events+1]={t=(i-1+math.max(-0.5,math.min(0.5,d)))/100,w=math.sqrt(env[i])}
    end
  end
  local total=0; for _,e in ipairs(events) do total=total+e.w end
  if total<=0 then error('Not enough onset peaks detected.') end
  local tau=2*math.pi
  -- How steadily onsets land on the beat, half-beat and quarter-beat grid of
  -- tempo b over the whole scan (three separate measurements).
  local function pulses(b)
    local x1,y1,x2,y2,x4,y4=0,0,0,0,0,0
    for _,e in ipairs(events) do
      local p=tau*e.t*b/60
      local c,s=math.cos(p),math.sin(p)
      local c2,s2=c*c-s*s,2*c*s
      x1=x1+e.w*c; y1=y1+e.w*s
      x2=x2+e.w*c2; y2=y2+e.w*s2
      x4=x4+e.w*(c2*c2-s2*s2); y4=y4+e.w*2*c2*s2
    end
    return math.sqrt(x1*x1+y1*y1)/total,math.sqrt(x2*x2+y2*y2)/total,math.sqrt(x4*x4+y4*y4)/total
  end
  local function coherence(b) local a,c,d=pulses(b); return 0.45*a+0.35*c+0.20*d end
  local function steadiness(b) local a,c,d=pulses(b); return a+c+d end
  local refined={}
  for i=1,math.min(12,#candidates) do
    local c=candidates[i]; local best,bv=c.b,-1
    local span=math.max(1.2,c.b*0.012)
    local step=math.min(0.10,15/fixedDuration)
    for b=math.max(60,c.b-span),math.min(200,c.b+span),step do
      local v=coherence(b)
      if v>bv then best,bv=b,v end
    end
    local center=best
    for b=math.max(60,center-step),math.min(200,center+step),0.005 do
      local v=coherence(b)
      if v>bv then best,bv=b,v end
    end
    best=math.floor(best*100+0.5)/100
    refined[#refined+1]={b=best,s=0.55*score(best)+1.25*bv,raw=score(best)}
  end
  table.sort(refined,function(x,y) return x.s>y.s end)
  -- Dotted rhythms (3-3-2, dancehall, reggaeton) put hits three quarters of a
  -- beat apart, which looks like a tempo four thirds too fast. That false tempo
  -- does not stay in step over time, so prefer the three-quarter candidate when
  -- it is clearly steadier across the whole scan.
  tempoNote=nil
  local top=refined[1]; local hold=1.8*steadiness(top.b)
  for i=2,#refined do
    local c=refined[i]
    if math.abs(c.b/top.b/.75-1)<.015 and c.raw>.05 and steadiness(c.b)>hold then
      table.remove(refined,i); table.insert(refined,1,c)
      tempoNote=string.format('Dotted rhythm: chose %.2f over %.2f - verify by ear.',c.b,top.b)
      break
    end
  end
  bpm=refined[1].b
  for _,c in ipairs(refined) do
    local distinct=math.abs(c.b-bpm)>0.75
    for _,p in ipairs(alternatives) do if math.abs(p.b-c.b)<0.75 then distinct=false end end
    if distinct then alternatives[#alternatives+1]=c end
    if #alternatives==4 then break end
  end
  status=tempoNote or refined[1].raw<0.18 and 'Weak rhythmic match - verify by ear.' or 'Analysis complete - verify by ear.'

end
local phase, bar, view, span, gridBPM = 0,0,0,8,nil
local anchor, originalBPM, proposal
local meter=4
local function base() return anchor or (phase+bar*60/bpm) end
-- Choose the first bar start near audible material, not a silent pre-roll bar.
local function alignmentBase()
  if anchor then return anchor end
  local origin=base()
  local maximum=0
  for _,v in ipairs(peaks) do maximum=math.max(maximum,v) end
  local threshold=math.max(0.0001,maximum*0.01)
  local first
  for i,v in ipairs(peaks) do
    if v>=threshold then first=(i-1)/100; break end
  end
  if not first then return origin end
  local barLength=meter*60/bpm
  return origin+math.max(0,math.floor((first-origin)/barLength+0.5))*barLength
end
local function lockGrid(t)
  local period=60/bpm
  local k=math.floor(t/period+1e-9)
  anchor=t; phase=t-k*period; bar=k%meter; gridBPM=bpm
end
local function align()
  if anchor then lockGrid(anchor); return end
  local period=60/bpm
  local bins={}; for j=0,99 do bins[j]=0 end
  for i=2,math.min(#env,fixedFrames)-1 do
    if env[i]>=env[i-1] and env[i]>env[i+1] then
      local t=(i-0.5)/100
      local k=math.floor((t%period)/period*100+0.5)%100
      local w=math.sqrt(env[i]); for d=-3,3 do bins[(k+d)%100]=bins[(k+d)%100]+w*(4-math.abs(d)) end
    end
  end
  local best=0; for j=1,99 do if bins[j]>bins[best] then best=j end end
  phase=best*period/100; bar=0; gridBPM=bpm
  -- Estimate bar phase from onset accents. This is a heuristic, not a downbeat classifier.
  local sums,counts={0,0,0,0},{0,0,0,0}
  for k=0,math.floor((fixedDuration-phase)/period) do
    local i=math.floor((phase+k*period)*100)+1; local v=0
    for j=math.max(1,i-3),math.min(math.min(#env,fixedFrames),i+3) do v=math.max(v,env[j]) end
    local q=k%meter+1; sums[q]=sums[q]+v; counts[q]=counts[q]+1
  end
  for j=1,meter do sums[j]=sums[j]/math.max(1,counts[j]) end
  for j=2,meter do if sums[j]>sums[bar+1] then bar=j-1 end end
end

-- Refine the selected tempo family against a fixed downbeat, using cached onsets.
local function refineAnchored()
  if not anchor then status='Set Downbeat first.'; return end
  local events={}; local mean=0
  for i=1,math.min(#env,fixedFrames) do mean=mean+env[i] end; mean=mean/math.min(#env,fixedFrames)
  for i=2,math.min(#env,fixedFrames)-1 do
    if env[i]>=env[i-1] and env[i]>env[i+1] and env[i]>mean*.35 then
      local den=env[i-1]-2*env[i]+env[i+1]
      local d=den<0 and .5*(env[i-1]-env[i+1])/den or 0
      events[#events+1]={t=(i-1+math.max(-.5,math.min(.5,d)))/100-anchor,w=math.sqrt(env[i])}
    end
  end
  if #events==0 then status='No usable onsets.'; return end
  -- Free phase coherence: a manually selected transient must not bias tempo.
  local function score(b,lo,hi)
    local x,y,x2,y2,total=0,0,0,0,0
    for _,e in ipairs(events) do
      if e.t>=lo and e.t<hi then
        local p=2*math.pi*e.t*b/60
        x=x+e.w*math.cos(p); y=y+e.w*math.sin(p)
        x2=x2+e.w*math.cos(2*p); y2=y2+e.w*math.sin(2*p); total=total+e.w
      end
    end
    return (.65*math.sqrt(x*x+y*y)+.35*math.sqrt(x2*x2+y2*y2))/math.max(total,1e-9)
  end
  local lo,hi=-anchor,fixedDuration-anchor
  local original=bpm; local best,bv=bpm,score(bpm,lo,hi)
  local width=math.max(.25,bpm*.005)
  for b=math.max(1,bpm-width),math.min(960,bpm+width),.01 do
    local v=score(b,lo,hi); if v>bv then best,bv=b,v end
  end
  best=math.floor(best*100+.5)/100
  local gain=score(best,lo,hi)-score(original,lo,hi)
  local mid=(lo+hi)/2
  -- Compare existing candidates using phase relative to the locked downbeat.
  -- Never replace the user's tempo automatically: offer an auditionable proposal.
  local function anchoredScore(b,l,h)
    local x1,x2,x4,total=0,0,0,0
    for _,e in ipairs(events) do
      if e.t>=l and e.t<h then
        local p=2*math.pi*e.t*b/60
        x1=x1+e.w*math.cos(p); x2=x2+e.w*math.cos(2*p)
        x4=x4+e.w*math.cos(4*p); total=total+e.w
      end
    end
    return (.5*x1+.3*x2+.2*x4)/math.max(total,1e-9)
  end
  local familyBest,familyScore=original,anchoredScore(original,lo,hi)
  for _,c in ipairs(alternatives) do
    local b=c.b
    -- Half/double remain explicit user choices.
    local ratio=b/original
    if math.abs(ratio-.5)>.025 and math.abs(ratio-2)>.05 then
      local v=anchoredScore(b,lo,hi)
      if v>familyScore and anchoredScore(b,lo,mid)>anchoredScore(original,lo,mid)+.01 and anchoredScore(b,mid,hi)>anchoredScore(original,mid,hi)+.01 then
        familyBest,familyScore=b,v
      end
    end
  end
  proposal=nil
  if familyBest~=original and familyScore>anchoredScore(original,lo,hi)+.025 then
    proposal=familyBest
    status=string.format('Alternative %.2f -> %.2f; audition with Use BPM.',original,familyBest)
    return
  end
  if gain>.015 and score(best,lo,mid)>=score(original,lo,mid)-.005 and score(best,mid,hi)>=score(original,mid,hi)-.005 and math.abs(best-original)*fixedDuration/original>.03 then
    proposal=best; status=string.format('Suggested %.2f -> %.2f; audition with Use BPM.',original,best)
  else status='Existing BPM retained - no convincing drift correction.' end

end

-- Audition uses a temporary PCM click item on the native project transport.
local project=r.EnumProjects(-1,'')
local preview, clickTrack, clickItem, clickTake, clickPath
local seek, clickVol, musicVol, clickOn, loopOn = 0, 0.55, 1, true, false
local saved, signature, paths = nil,nil,{}
local both=r.GetExtState('FTM','both')=='1'
local scroll=r.GetExtState('FTM','scroll')=='1'
local lastCursor
local waveCache={}
local waveDebug="Waveform: waiting for read"
local sync=r.GetExtState('FTM','sync')=='1'
local zoomMode=r.GetExtState('FTM','zoom'); if zoomMode=='' then zoomMode='Auto' end
local positioned=false
local sourceOffset=r.GetMediaItemTakeInfo_Value(take,'D_STARTOFFS')

local function valid(ptr,kind) return ptr and r.ValidatePtr2(project,ptr,kind) end
local function sameAudio()
  return valid(item,'MediaItem*') and r.GetActiveTake(item)==take and math.abs(r.GetMediaItemInfo_Value(item,'D_LENGTH')-len)<1e-6 and math.abs(r.GetMediaItemTakeInfo_Value(take,'D_PLAYRATE')-rate)<1e-6 and math.abs(r.GetMediaItemTakeInfo_Value(take,'D_STARTOFFS')-sourceOffset)<1e-6
end
local function refreshPosition()
  local p=r.GetMediaItemInfo_Value(item,'D_POSITION')
  if math.abs(p-pos)>1e-9 then
    start=p
    pos=p; waveCache={}; lastCursor=nil
    status='Item position changed; waveform refreshed.'
  end
end
local function cleanupClick()
  if valid(clickTrack,'MediaTrack*') then r.DeleteTrack(clickTrack) end
  clickTrack,clickItem,clickTake=nil,nil,nil
  for _,p in ipairs(paths) do os.remove(p) end
  paths={}; clickPath=nil
end
local function stopPreview()
  if not saved then return end
  r.OnStopButtonEx(project)
  cleanupClick()
  if valid(item,'MediaItem*') then r.SetMediaItemInfo_Value(item,'D_VOL',saved.vol) end
  r.SetEditCurPos2(project,sync and (start+seek) or saved.cursor,false,false)
  r.GetSetRepeatEx(project,saved.repeatState)
  if saved.metro and r.EnumProjects(-1,'')==project and r.GetToggleCommandState(40364)==0 then r.Main_OnCommand(40364,0) end
  saved=nil; preview=false; signature=nil; r.UpdateArrange()
end
r.atexit(stopPreview)
local fluid, fluidKey, fluidVersion = nil,nil,0
local ignoreIntro, forceFluid = false,false
local classicTracker=r.GetExtState('FTM','tracker')=='classic'
local extraAnchors, anchorKey = {},nil
local relax = {} -- keyed by anchor time; 0 means automatic bar count
local function fixedKey() return string.format('%.9f/%.9f/%d/%d/%.9f',bpm,phase,bar,meter,base()) end
local function activeFluid() return fluid and fluidKey==fixedKey() and fluid or nil end
local function analyseFluid()
  stopPreview()
  if not sameAudio() then status='Audio changed; rerun.'; return end
  if meter~=4 then status='Fluid preview currently supports 4/4 only.'; return end
  local seed=alignmentBase(); local period=60/bpm
  if seed<0 or seed>=duration or period<.2 or period>2 then status='Choose a valid downbeat and BPM (30-300).'; return end
  if ignoreIntro and not anchor then status='Set Downbeat first to exclude the intro.'; return end
  -- Compare phase coherence across windows at the selected BPM, without
  -- changing the BPM or the original tracking algorithm.
  if not forceFluid and not (anchorKey==fixedKey() and #extraAnchors>0) then
    local half=period*8
    local ref,good,total=nil,0,0
    for t=seed,duration-2*half,half*2 do
      local x,y,w=0,0,0
      for i=math.max(2,math.ceil(t*100)+1),math.min(#env-1,math.floor((t+2*half)*100)+1) do
        if env[i]>=env[i-1] and env[i]>env[i+1] then
          local a=math.sqrt(env[i]); local q=2*math.pi*((i-1)/100-seed)/period
          x=x+a*math.cos(q); y=y+a*math.sin(q); w=w+a
        end
      end
      total=total+1
      if w>0 and math.sqrt(x*x+y*y)/w>=.13 then
        local ph=math.atan(y,x)/(2*math.pi)
        if not ref then ref=ph end
        local d=ph-ref; d=d-math.floor(d+.5)
        if math.abs(d)<.08 then good=good+1 end
      end
    end
    if total>=5 and good/total>=.9 then
      fluid=nil; status='Stable selected BPM retained. Force Fluid to override.'; return
    end
  end
  -- Track both directions from the selected musical anchor. A local onset
  -- template uses beat and offbeat evidence; bounded corrections avoid jumps.
  local function onset(t)
    local i=math.floor(t*100+.5)+1
    return math.sqrt(math.max(env[i] or 0,env[i-1] or 0,env[i+1] or 0))
  end
  local function walkClassic(dir,origin,index)
    local result={}; local t=origin or seed; local p=period; local k=index or 0
    while true do
      local predicted=t+dir*p
      if predicted<0 or predicted>=duration then break end
      local best,score=predicted,-math.huge
      for j=-10,10 do
        local d=j*p*.018; local q=predicted+d
        if q>=0 and q<duration then
          local v=onset(q)+.35*onset(q+dir*p*.5)+.25*onset(q+dir*p)-.45*(j/10)^2
          if v>score then best,score=q,v end
        end
      end
      local correction=best-predicted
      -- Slow tempo adaptation, faster phase adaptation.
      t=predicted+correction*.65
      p=math.max(period*.75,math.min(period*1.25,p+dir*correction*.12))
      k=k+dir; result[#result+1]={t=t,k=k}
    end
    return result
  end
  -- Whole-song tracking: every possible beat path from the anchor is scored
  -- (dynamic programming over beat position and beat length), then the best
  -- complete path is kept. A fill, a push or a drum break therefore costs a
  -- little score instead of permanently knocking the tracker off the beat.
  local strength
  local FIT=2 -- beats either side used to smooth out per-hit jitter
  local function onsetStrength()
    if strength then return strength end
    local n=#env; local s,sum={},{[0]=0}
    for i=1,n do sum[i]=sum[i-1]+env[i] end
    local sq={[0]=0}; for i=1,n do sq[i]=sq[i-1]+env[i]^2 end
    local W=400 -- compare each onset with the surrounding +/- 4 seconds
    local floor=sum[n]/n*.25
    for i=1,n do
      local lo,hi=math.max(0,i-W),math.min(n,i+W); local c=hi-lo
      local m=(sum[hi]-sum[lo])/c; local sd=math.sqrt(math.max(0,(sq[hi]-sq[lo])/c-m*m))
      s[i]=math.max(-.5,math.min(4,(env[i]-m)/(sd+floor+1e-12)))
    end
    -- Light smoothing so a hit one frame off the path still counts.
    strength={}
    for i=1,n do strength[i]=.5*s[i]+.25*((s[i-1] or 0)+(s[i+1] or 0)) end
    return strength
  end
  local function walk(dir,origin,index,limit)
    if classicTracker then return walkClassic(dir,origin,index) end
    local s=onsetStrength(); local t0,k0=origin or seed,index or 0
    local i0=math.floor(t0*100+.5)+1
    local stop=limit and math.min(duration,limit) or duration
    local n=dir>0 and math.min(#env,math.floor(stop*100))-i0 or i0-1
    local P=period*100
    local Lmin,Lmax=math.max(4,math.ceil(P*.8)),math.floor(P*1.25)
    if n<Lmin then return {} end
    local best,from={},{}
    -- best[f][L]: score of the best path with a beat f frames from the anchor
    -- reached by a beat of L frames.
    local span=math.max(2,math.ceil(P*.06)); local cost={}
    for d=0,span do cost[d]=.1*(d/P*100)^2 end
    local prior={}; for L=Lmin,Lmax do prior[L]=3*((L-P)/P)^2 end
    for f=Lmin,n do
      local row,back={},{}; local i=i0+dir*f; local o=s[i] or 0
      for L=Lmin,Lmax do
        local g=f-L
        if g==0 then row[L]=o-prior[L]; back[L]=0
        else
          local prev=g>0 and best[g]
          if prev then
            local v,b=-math.huge,nil
            for q=math.max(Lmin,L-span),math.min(Lmax,L+span) do
              local pv=prev[q]
              if pv then local c=pv-cost[q>L and q-L or L-q]; if c>v then v,b=c,q end end
            end
            if b then
              local hf=L//2
              row[L]=v+o+.2*(s[i-dir*hf] or 0)-prior[L]; back[L]=b
            end
          end
        end
      end
      best[f]=row; from[f]=back
    end
    local f,L,v=nil,nil,-math.huge
    for e=math.max(Lmin,n-math.floor(P)),n do for q,x in pairs(best[e]) do if x>v then f,L,v=e,q,x end end end
    if not f then return {} end
    local path={}
    while f>0 do path[#path+1]=f; local q=from[f][L]; f=f-L; L=q end
    local m=#path; local pts={[0]={t=0,w=4}}
    for j=1,m do
      -- Sub-frame peak position near the chosen frame.
      local f=path[m+1-j]; local i=i0+dir*f; local b,bv=i,-math.huge
      for q=i-2,i+2 do local e=env[q] or -1; if e>bv then b,bv=q,e end end
      local x,y,z=env[b-1] or 0,env[b] or 0,env[b+1] or 0; local den=x-2*y+z
      local d=(den<0 and y>=x and y>=z) and .5*(x-z)/den or 0
      local w=math.max(.05,s[i]+.5)
      pts[j]={t=dir*(b+d-i0),w=w}
    end
    -- Remove per-hit jitter: weighted straight-line fit across nearby beats.
    local result={}
    for j=1,m do
      local sw,sx,sy,sxx,sxy=0,0,0,0,0
      for q=math.max(0,j-FIT),math.min(m,j+FIT) do
        local e=pts[q]; local x=q-j; local w=e.w*(1-math.abs(x)/(FIT+1))
        sw=sw+w; sx=sx+w*x; sy=sy+w*e.t; sxx=sxx+w*x*x; sxy=sxy+w*x*e.t
      end
      local den=sw*sxx-sx*sx
      local at=den>1e-9 and (sy*sxx-sx*sxy)/den or pts[j].t
      local t=t0+dir*at/100
      local last=result[#result]
      if t<0 or t>=stop or (last and (t-last.t)*dir<=period*.5) then break end
      result[#result+1]={t=t,k=k0+dir*j}
    end
    return result
  end
  if anchorKey~=fixedKey() then extraAnchors={}; relax={}; anchorKey=fixedKey() end
  -- Tracking beyond the next anchor is discarded, so stop shortly after it.
  local function reach(at) return at and at+period*meter*1.5 or nil end
  local back,forward=ignoreIntro and {} or walk(-1),walk(1,seed,0,reach(extraAnchors[1])); local beats={}
  for i=#back,1,-1 do beats[#beats+1]=back[i] end
  beats[#beats+1]={t=seed,k=0}
  for _,b in ipairs(forward) do beats[#beats+1]=b end
  -- Smooth to one tempo per complete bar; audition exactly the same grid
  -- that will be applied, not the unsmoothed onset guesses.
  local bars={}; for _,b in ipairs(beats) do if b.k%meter==0 then bars[#bars+1]=b end end
  local pending
  for index,at in ipairs(extraAnchors) do
    local limit=reach(extraAnchors[index+1])
    if pending then
      local first=bars[#bars]; local n=relax[pending]
      if n==0 then n=math.max(1,math.floor((at-first.t)/(period*meter)+.5)) end
      local step=(at-first.t)/n
      for j=1,n do bars[#bars+1]={t=j==n and at or first.t+j*step,k=first.k+j*meter} end
      local k=bars[#bars].k
      pending=nil
      if relax[at]~=nil then pending=at else
        for _,b in ipairs(walk(1,at,k,limit)) do if b.k%meter==0 then bars[#bars+1]=b end end
      end
    else
    local nearest,dist=nil,math.huge
    for i,b in ipairs(bars) do if b.t>seed and math.abs(b.t-at)<dist then nearest,dist=i,math.abs(b.t-at) end end
    if nearest and nearest>1 then
      local prev=bars[nearest-1]
      if at-prev.t<period*meter*.5 then nearest=nearest-1; prev=bars[nearest-1] end
      if prev and prev.t>=seed and at-prev.t>=period*meter*.5 then
        local k=bars[nearest].k
        for i=#bars,nearest,-1 do bars[i]=nil end
        bars[#bars+1]={t=at,k=k}
        if relax[at]~=nil then pending=at else
          for _,b in ipairs(walk(1,at,k,limit)) do if b.k%meter==0 then bars[#bars+1]=b end end
        end
      end
    end
    end
  end
  if pending then
    -- Until a closing anchor is added, hold the selected tempo.
    local a=bars[#bars]; local t,k=a.t,a.k
    while t+period*meter<duration do t=t+period*meter; k=k+meter; bars[#bars+1]={t=t,k=k} end
  end
  if not pending and #extraAnchors>0 and #bars>0 and bars[#bars].t+period*meter*2<duration then
    -- The last usable anchor was not the last one in the list: finish the song.
    local a=bars[#bars]
    for _,b in ipairs(walk(1,a.t,a.k)) do if b.k%meter==0 then bars[#bars+1]=b end end
  end
  if #bars<2 then status='Not enough complete bars for fluid analysis.'; return end
  local grid={}; local low,high=math.huge,0
  for i=1,#bars-1 do
    local a,z=bars[i],bars[i+1]; local p=(z.t-a.t)/meter
    a.bpm=60/p; low=math.min(low,a.bpm); high=math.max(high,a.bpm)
    for j=0,meter-1 do grid[#grid+1]={t=a.t+j*p,k=a.k+j} end
  end
  local tail=bars[#bars]; tail.bpm=bars[#bars-1].bpm
  local p=60/tail.bpm
  local j=0
  while tail.t+j*p<duration do grid[#grid+1]={t=tail.t+j*p,k=tail.k+j}; j=j+1 end
  fluid={grid=grid,bars=bars,low=low,high=high}; fluidKey=fixedKey(); fluidVersion=fluidVersion+1
  status=string.format('Fluid: %.2f - %.2f BPM | %d bars; audition before applying.',low,high,#bars)
end
local function applyFluid()
  stopPreview()
  local f=activeFluid(); if not f then status='Analyse fluid tempo first.'; return end
  if r.EnumProjects(-1,'')~=project or not sameAudio() then status='Audio/project changed; rerun.'; return end
  refreshPosition()
  if r.CountTempoTimeSigMarkers(project)>0 then status='Existing tempo map: use a fresh project for this preview.'; return end
  local num,den=r.TimeMap_GetTimeSigAtTime(project,0)
  if num~=4 or den~=4 then status='Project must be 4/4.'; return end
  if r.GetPlayStateEx(project)~=0 then status='Stop transport first.'; return end
  if r.MB('Apply experimental bar-by-bar tempo map? Project tempo before the first mapped bar may change. Selected audio stays in place. Other beat-based items may move. Use a test project.','Fluid Tempo Mapper',4)~=6 then return end
  r.Undo_BeginBlock2(project); r.PreventUIRefresh(1)
  local ok,err=pcall(function()
    r.SetMediaItemInfo_Value(item,'C_BEATATTACHMODE',0)
    -- Set initial tempo so the first mapped downbeat is an exact bar start.
    local first=f.bars[1]; local at=start+first.t
    if at>1e-6 then
      local measures=math.max(1,math.floor(at*bpm/240+.5))
      r.SetCurrentBPM(project,240*measures/at,false)
    else r.SetCurrentBPM(project,first.bpm,false) end
    for _,b in ipairs(f.bars) do
      assert(r.SetTempoTimeSigMarker(project,-1,start+b.t,-1,-1,b.bpm,4,4,false),'Tempo marker failed')
    end
    assert(sameAudio() and math.abs(r.GetMediaItemInfo_Value(item,'D_POSITION')-pos)<1e-6,'Audio timing changed')
    for _,b in ipairs(f.bars) do
      local beat=r.TimeMap2_timeToBeats(project,start+b.t)
      assert(math.min(math.abs(beat),math.abs(beat-4))<.002,'Bar verification failed')
    end
  end)
  r.PreventUIRefresh(-1); r.Undo_EndBlock2(project,'Fluid Tempo Mapper: apply fluid grid',-1)
  if not ok then r.Undo_DoUndo2(project); status='Fluid apply rolled back: '..tostring(err) else status='Fluid map applied; audio timing verified. Ctrl+Z to undo.' end
  r.UpdateArrange()
end
local function stretchFixed(mode)
  stopPreview()
  local f=activeFluid()
  if not f then status='Analyse Fluid Tempo first (Force Fluid if needed).'; return end
  if r.EnumProjects(-1,'')~=project or not sameAudio() then status='Audio/project changed; rerun.'; return end
  refreshPosition()
  if r.GetPlayStateEx(project)~=0 then status='Stop transport first.'; return end
  if r.CountTempoTimeSigMarkers(project)>0 then status='Use a fixed-tempo project without tempo markers.'; return end
  local num,den,projectBPM=r.TimeMap_GetTimeSigAtTime(project,0)
  if num~=4 or den~=4 then status='Stretch preview requires a 4/4 project.'; return end
  if math.abs(rate-1)>1e-8 or r.GetTakeNumStretchMarkers(take)>0 or math.abs(duration-len)>.02 then status='Use an unwarped audio item at playback rate 1.0.'; return end
  local src=r.GetMediaItemTake_Source(take)
  local filename=r.GetMediaSourceFileName(src,'')
  local slen,isQN=r.GetMediaSourceLength(src)
  -- These limits only matter when the analysed item itself is copied; stems are
  -- each checked against their own source further down.
  if not mode then
    if not filename or filename=='' or isQN then status='Stretch copy needs an ordinary audio file as its source.'; return end
    if r.GetMediaSourceParent(src) then status='Section/reversed source: glue the analysed item first.'; return end
    if sourceOffset<0 then status='Analysed item starts before its audio file; trim its start first.'; return end
  end
  local ok,value=r.GetUserInputs('Stretch to fixed BPM',1,'Target = project BPM',string.format('%.6f',projectBPM))
  if not ok then return end
  local target=tonumber(value)
  if not target or target<30 or target>300 or math.abs(target-projectBPM)>.00001 then status='Set project to target BPM first, then retry.'; return end
  local first=f.bars[1]; local step=240/target
  -- Stretch map for an item starting with the analysed one but keeping its own
  -- length and source offset. Returns the markers and the corrected length.
  local function buildPoints(off,length)
    local points={{dst=0,src=off}}
    local function add(d,s)
      local last=points[#points]
      if math.abs(d-last.dst)<1e-8 and math.abs(s-last.src)<1e-8 then return end
      assert(d>last.dst and s>last.src,'Non-monotonic stretch map')
      points[#points+1]={dst=d,src=s}
    end
    local last
    for _,b in ipairs(f.bars) do
      assert(b.t>=0,'Bar outside item')
      if b.t>=length-.001 then break end
      add(first.t+(b.k-first.k)/4*step,off+b.t); last=b
    end
    assert(last,'Item ends before the first bar')
    add(first.t+(last.k-first.k)/4*step+(length-last.t)*last.bpm/target,off+length)
    return points,points[#points].dst
  end
  local points,newLen
  if not mode then
    -- An item can run on past the end of its file; stop at the real audio.
    local good,a,b=pcall(buildPoints,sourceOffset,math.min(len,slen-sourceOffset))
    if not good then status='Stretch map rejected: '..tostring(a):gsub('^.-:%d+: ',''); return end
    points,newLen=a,b
  end
  local q=r.TimeMap2_timeToQN(project,pos+first.t)
  local dest=r.TimeMap2_QNToTime(project,math.floor(q/4+0.5)*4)-first.t
  if dest< -1e-8 then dest=dest+step end
  dest=math.max(0,dest)
  if mode then
    local targets, skipped, reasons = {}, 0, {}
    local function consider(it)
      if it==item then return end
      local tk=r.GetActiveTake(it)
      local function near(a,b) return math.abs(a-b)<=.002 end
      local function skip(why)
        skipped=skipped+1
        reasons[#reasons+1]='- '..(tk and r.GetTakeName(tk) or '(no take)')..': '..why
      end
      if not tk or r.TakeIsMIDI(tk) then return skip('not an audio item') end
      if r.GetMediaItemInfo_Value(it,'C_LOCK')~=0 then return skip('item is locked') end
      local shift=r.GetMediaItemInfo_Value(it,'D_POSITION')-pos
      if not near(shift,0) then return skip(string.format('starts %.3f s %s the analysed item',math.abs(shift),shift>0 and 'after' or 'before')) end
      if math.abs(r.GetMediaItemTakeInfo_Value(tk,'D_PLAYRATE')-1)>1e-8 then return skip('playback rate is not 1.0') end
      if r.GetTakeNumStretchMarkers(tk)>0 then return skip('already has stretch markers') end
      local ts=r.GetMediaItemTake_Source(tk)
      local tl,tqn=r.GetMediaSourceLength(ts)
      local off=r.GetMediaItemTakeInfo_Value(tk,'D_STARTOFFS')
      if tqn or r.GetMediaSourceParent(ts) then return skip('section/reversed source; glue it first') end
      -- Full-length stems share the analysed offset; stems rendered from a
      -- trimmed item start at zero.
      if off<0 or not (near(off,sourceOffset) or near(off,0)) then return skip(string.format('start in source is %.3f s, expected %.3f s',off,sourceOffset)) end
      -- Loop source and small length differences are harmless: use the audio
      -- that really exists, up to one pass through the file.
      local length=math.min(r.GetMediaItemInfo_Value(it,'D_LENGTH'),tl-off)
      if length<len*.5 then return skip(string.format('only %.1f s long',length)) end
      local good,pts,out=pcall(buildPoints,off,length)
      if not good then return skip(tostring(pts):gsub('^.-:%d+: ','')) end
      targets[#targets+1]={it=it,tk=tk,off=off,points=pts,newLen=out}
    end
    if mode=='tracks' then
      for i=0,r.CountSelectedTracks(project)-1 do
        local tr=r.GetSelectedTrack(project,i)
        for j=0,r.CountTrackMediaItems(tr)-1 do consider(r.GetTrackMediaItem(tr,j)) end
      end
    else
      for i=0,r.CountSelectedMediaItems(project)-1 do consider(r.GetSelectedMediaItem(project,i)) end
    end
    local why=#reasons>0 and '\n\nSkipped:\n'..table.concat(reasons,'\n'):sub(1,3000) or ''
    if #targets==0 then
      status=skipped==0 and 'Select the stems first (the analysed item is left alone).' or 'None of the selected items could be stretched.'
      if skipped>0 then r.MB('Nothing was changed.'..why,'Fluid Tempo Mapper',0) end
      return
    end
    if r.MB(string.format('Stretch %d selected audio items in place to %.3f BPM?\nThe analysed item is left alone.\nItems must contain the same recording timing.\nAll corrected items move to %.3f s. Ctrl+Z undoes the batch.',#targets,target,dest)..why,'Fluid Tempo Mapper',4)~=6 then return end
    local backups={}
    for i,t in ipairs(targets) do
      local ok,chunk=r.GetItemStateChunk(t.it,'',false)
      if not ok then status='Cannot back up target item; no changes made.'; return end
      backups[i]=chunk
    end
    r.Undo_BeginBlock2(project); r.PreventUIRefresh(1)
    local success,err=pcall(function()
      for _,t in ipairs(targets) do
        assert(r.SetMediaItemInfo_Value(t.it,'C_BEATATTACHMODE',0))
        assert(r.SetMediaItemInfo_Value(t.it,'B_LOOPSRC',0))
        assert(r.SetMediaItemInfo_Value(t.it,'D_POSITION',dest))
        assert(r.SetMediaItemInfo_Value(t.it,'D_LENGTH',t.newLen))
        assert(r.SetMediaItemTakeInfo_Value(t.tk,'B_PPITCH',1))
        for _,p in ipairs(t.points) do
          assert(r.SetTakeStretchMarker(t.tk,-1,p.dst,p.src)>=0,'Marker insertion failed')
        end
        assert(r.GetTakeNumStretchMarkers(t.tk)==#t.points,'Marker count mismatch')
        for i,p in ipairs(t.points) do
          local rv,d,sp=r.GetTakeStretchMarker(t.tk,i-1)
          assert(rv>=0 and math.abs(d-p.dst)<.0001 and math.abs(sp-p.src)<.0001,'Marker verification failed')
        end
        r.UpdateItemInProject(t.it)
      end
    end)
    local restored=true
    if not success then
      for i,t in ipairs(targets) do
        if not r.SetItemStateChunk(t.it,backups[i],false) then restored=false end
      end
    end
    r.PreventUIRefresh(-1); r.Undo_EndBlock2(project,'Fluid Tempo Mapper: stretch selected '..mode,-1); r.UpdateArrange()
    status=success and string.format('Stretched %d items | %d skipped | Ctrl+Z to undo.',#targets,skipped) or ('Batch failed: '..tostring(err)..(restored and ' | restored' or ' | use Ctrl+Z'))
    return
  end
  if r.MB(string.format('Create a corrected copy at %.3f BPM on a new track?\nOriginal audio and project tempo stay unchanged.\nMute the original manually before listening.\n%d stretch markers; %.2f seconds output.',target,#points,newLen),'Fluid Tempo Mapper',4)~=6 then return end
  local track,ownedSource
  r.Undo_BeginBlock2(project); r.PreventUIRefresh(1)
  local success,err=pcall(function()
    ownedSource=r.PCM_Source_CreateFromFile(filename); assert(ownedSource,'Cannot open source')
    local idx=r.CountTracks(project); r.InsertTrackAtIndex(idx,false); track=r.GetTrack(project,idx); assert(track,'Cannot create track')
    r.GetSetMediaTrackInfo_String(track,'P_NAME',string.format('FTM %.2f BPM',target),true)
    local copy=r.AddMediaItemToTrack(track); assert(copy,'Cannot create item')
    local ct=r.AddTakeToMediaItem(copy); assert(ct,'Cannot create take')
    r.SetMediaItemTake_Source(ct,ownedSource); ownedSource=nil
    r.SetMediaItemInfo_Value(copy,'C_BEATATTACHMODE',0)
    r.SetMediaItemInfo_Value(copy,'B_LOOPSRC',0)
    r.SetMediaItemInfo_Value(copy,'D_POSITION',dest)
    r.SetMediaItemInfo_Value(copy,'D_LENGTH',newLen)
    r.SetMediaItemTakeInfo_Value(ct,'D_PLAYRATE',1)
    r.SetMediaItemTakeInfo_Value(ct,'D_STARTOFFS',sourceOffset)
    r.SetMediaItemTakeInfo_Value(ct,'B_PPITCH',1)
    r.SetMediaItemTakeInfo_Value(ct,'I_PITCHMODE',r.GetMediaItemTakeInfo_Value(take,'I_PITCHMODE'))
    r.GetSetMediaItemTakeInfo_String(ct,'P_NAME',string.format('FTM %.2f BPM - %s',target,r.GetTakeName(take)),true)
    for _,p in ipairs(points) do assert(r.SetTakeStretchMarker(ct,-1,p.dst,p.src)>=0,'Stretch marker failed') end
    assert(r.GetTakeNumStretchMarkers(ct)==#points,'Marker count mismatch')
    for i,p in ipairs(points) do
      local rv,d,s=r.GetTakeStretchMarker(ct,i-1)
      assert(rv>=0 and math.abs(d-p.dst)<.0001 and math.abs(s-p.src)<.0001,'Marker verification failed')
    end
    assert(sameAudio() and math.abs(r.GetMediaItemInfo_Value(item,'D_POSITION')-pos)<1e-6,'Original changed')
    r.UpdateItemInProject(copy)
  end)
  if not success then
    if track then r.DeleteTrack(track) end
    if ownedSource then r.PCM_Source_Destroy(ownedSource) end
  end
  r.PreventUIRefresh(-1); r.Undo_EndBlock2(project,'Fluid Tempo Mapper: stretch copy',-1); r.UpdateArrange()
  status=success and string.format('Stretch copy created: %.2f BPM | %d markers. Mute original.',target,#points) or ('Stretch failed: '..tostring(err))
end

local function makeClick()
  cleanupClick()
  local fs=24000; local samples=math.ceil(duration*fs); local period=60/bpm
  local function tone(freq,amp)
    local t={}; for i=0,math.floor(fs*.035)-1 do
      local v=math.sin(2*math.pi*freq*i/fs)*math.exp(-i/(fs*.009))*amp
      t[#t+1]=string.pack('<i2',math.floor(v*32767))
    end; return table.concat(t)
  end
  local normal,accent=tone(1100,.65),tone(1900,.9)
  local path=r.GetResourcePath()..'/FTM_preview_'..tostring(math.floor(r.time_precise()*1000000))..'.wav'
  paths[#paths+1]=path
  local f=assert(io.open(path,'wb'))
  f:write('RIFF',string.pack('<I4',36+samples*2),'WAVEfmt ',string.pack('<I4I2I2I4I4I2I2',16,1,1,fs,fs*2,2,16),'data',string.pack('<I4',samples*2))
  local cursor=0
  local events={}; local fgrid=activeFluid()
  if fgrid then events=fgrid.grid else for k=math.ceil(-phase/period),math.floor((duration-phase)/period) do events[#events+1]={t=phase+k*period,k=k-bar} end end
  for _,event in ipairs(events) do
    local at=math.max(0,math.floor(event.t*fs+.5))
    if at>=cursor and at<samples then
      f:write(string.rep('\0',(at-cursor)*2)); local wave=event.k%meter==0 and accent or normal
      wave=wave:sub(1,(samples-at)*2); f:write(wave); cursor=at+#wave/2
    end
  end
  f:write(string.rep('\0',(samples-cursor)*2)); f:close()
  local n=r.CountTracks(project); r.InsertTrackAtIndex(n,false); clickTrack=r.GetTrack(project,n)
  assert(clickTrack,'Cannot create click track')
  r.GetSetMediaTrackInfo_String(clickTrack,'P_NAME','FTM temporary audition click',true)
  r.SetMediaTrackInfo_Value(clickTrack,'D_VOL',clickOn and clickVol or 0)
  r.SetMediaTrackInfo_Value(clickTrack,'B_SOLO_DEFEAT',1)
  clickItem=r.AddMediaItemToTrack(clickTrack); clickTake=r.AddTakeToMediaItem(clickItem)
  local source=assert(r.PCM_Source_CreateFromFile(path),'Cannot load click WAV')
  r.SetMediaItemTake_Source(clickTake,source)
  r.SetMediaItemInfo_Value(clickItem,'C_BEATATTACHMODE',0)
  r.SetMediaItemInfo_Value(clickItem,'D_POSITION',start)
  r.SetMediaItemInfo_Value(clickItem,'D_LENGTH',duration)
  r.SetMediaItemInfo_Value(clickItem,'D_FADEINLEN',0); r.SetMediaItemInfo_Value(clickItem,'D_FADEOUTLEN',0)
  r.UpdateArrange()
end
local function sig() return string.format('%.9f/%.9f/%d/%d',bpm,phase,bar,meter)..'/'..tostring(activeFluid() and fluidVersion or 0) end
local function playAt(t)
  if r.EnumProjects(-1,'')~=project then return end
  if not valid(item,'MediaItem*') or r.GetActiveTake(item)~=take then status='Item changed; rerun.' return end
  if not sameAudio() then status='Audio changed; rerun.' return end
  if not saved then refreshPosition() end
  if not saved then
    if r.GetPlayStateEx(project)~=0 then status='Stop REAPER transport before audition.' return end
    saved={cursor=r.GetCursorPositionEx(project),repeatState=r.GetSetRepeatEx(project,-1),vol=r.GetMediaItemInfo_Value(item,'D_VOL'),metro=r.GetToggleCommandState(40364)==1}
    if saved.metro then r.Main_OnCommand(40364,0) end
    r.GetSetRepeatEx(project,0)
  end
  r.OnStopButtonEx(project)
  local ok,err=pcall(function()
    if signature~=sig() or not valid(clickTrack,'MediaTrack*') then makeClick(); signature=sig() end
    r.SetMediaItemInfo_Value(item,'D_VOL',saved.vol*musicVol)
    seek=math.max(0,math.min(duration-.05,t)); r.SetEditCurPos2(project,start+seek,false,false)
    r.OnPlayButtonEx(project); preview=true
  end)
  if not ok then stopPreview(); status=tostring(err) end
end
local function tickPreview()
  if not preview then return end
  if r.EnumProjects(-1,'')~=project or not valid(item,'MediaItem*') then stopPreview(); return end
  if r.GetPlayStateEx(project)&1==0 then stopPreview(); return end
  local t=r.GetPlayPositionEx(project)-start
  if t>=duration then if loopOn then playAt(0) else stopPreview() end; return end
  if signature~=sig() then local oldSeek=seek; playAt(t); seek=oldSeek end
  if valid(clickTrack,'MediaTrack*') then r.SetMediaTrackInfo_Value(clickTrack,'D_VOL',clickOn and clickVol or 0) end
  if saved then r.SetMediaItemInfo_Value(item,'D_VOL',saved.vol*musicVol) end
end

local function apply(doAlign)
  stopPreview()
  if not r.ValidatePtr2(0,item,'MediaItem*') or r.GetActiveTake(item)~=take then status='Selected take no longer exists.' return end
  if not sameAudio() then status='Audio changed; rerun analysis.' return end
  refreshPosition()
  if r.CountTempoTimeSigMarkers(0)>0 then r.MB('Existing tempo map detected. Test in a new project.','Fluid Tempo Mapper',0) return end
  if doAlign then
    -- TimeMap_GetTimeSigAtTime returns numerator, denominator, tempo.
    local numerator,denominator=r.TimeMap_GetTimeSigAtTime(0,0)
    if numerator~=meter or denominator~=4 then status='Project time signature must match selected meter.' return end
  end
  local msg=doAlign and 'Align by moving selected item to a bar boundary (no stretching). Other items may follow tempo change.' or 'Preserve selected item position and timing. Other items may follow tempo change.'
  if r.MB(string.format('Set project tempo to %.2f BPM?\n%s',bpm,msg),'Fluid Tempo Mapper',4)~=6 then return end
  r.Undo_BeginBlock(); r.PreventUIRefresh(1)
  r.SetMediaItemInfo_Value(item,'C_BEATATTACHMODE',0)
  r.SetCurrentBPM(0,bpm,false)
  if doAlign then
    local selectedAnchor=alignmentBase()
    local relative=start-pos+selectedAnchor
    local absolute=pos+relative
    local _,measure=r.TimeMap2_timeToBeats(project,absolute)
    local phrase=math.floor(measure/4)*4
    local target=r.TimeMap2_beatsToTime(project,0,phrase)
    local nextBar=r.TimeMap2_beatsToTime(project,0,phrase+4)
    if math.abs(nextBar-absolute)<math.abs(target-absolute) then phrase=phrase+4; target=nextBar end
    while target-relative<0 do phrase=phrase+4; target=r.TimeMap2_beatsToTime(project,0,phrase) end
    r.SetMediaItemInfo_Value(item,'D_POSITION',target-relative)
    refreshPosition()
    waveCache={}
    if sync then r.SetEditCurPos2(project,start+seek,false,false); lastCursor=nil end
    local errorSeconds=math.abs(start+selectedAnchor-target)
    status=errorSeconds<.0001 and 'Aligned to four-bar boundary; verified.' or 'Alignment verification failed; Ctrl+Z to undo.'

  end
  r.PreventUIRefresh(-1); r.UpdateArrange(); r.Undo_EndBlock('Fluid Tempo Mapper: apply fixed grid',-1)
  if not doAlign then status='Applied. Ctrl+Z to undo.' end
end
local storedMap
local function mapCheck(m)
  assert(m.bpm>=30 and m.bpm<=300 and m.len>0 and m.off>=0 and m.full>=m.off+m.len-.002,'Invalid map metadata')
  assert(#m.points>=2 and #m.points<=100000,'Invalid marker count')
  for i,p in ipairs(m.points) do
    assert(p.d>=0 and p.s>=0 and p.s<=m.len+.0001 and math.abs(p.z)<=1,'Invalid marker')
    if i>1 then assert(p.d>m.points[i-1].d and p.s>m.points[i-1].s,'Non-monotonic map') end
  end
  assert(math.abs(m.points[1].d)<.0001 and math.abs(m.points[1].s)<.0001 and math.abs(m.points[#m.points].s-m.len)<.0001,'Map must cover full item')
end
local function copyMap()
  assert(r.CountSelectedMediaItems(project)==1,'Select one corrected item')
  local it=r.GetSelectedMediaItem(project,0); local tk=r.GetActiveTake(it)
  assert(tk and not r.TakeIsMIDI(tk) and math.abs(r.GetMediaItemTakeInfo_Value(tk,'D_PLAYRATE')-1)<1e-8,'Use audio at take rate 1')
  local src=r.GetMediaItemTake_Source(tk); local full,qn=r.GetMediaSourceLength(src)
  assert(not qn and not r.GetMediaSourceParent(src),'Use normal audio source')
  local _,_,pb=r.TimeMap_GetTimeSigAtTime(project,0)
  local ok,v=r.GetUserInputs('Copy stretch map',1,'Reference BPM',tostring(pb)); if not ok then return end
  local m={bpm=tonumber(v),off=r.GetMediaItemTakeInfo_Value(tk,'D_STARTOFFS'),full=full,points={}}
  local n=r.GetTakeNumStretchMarkers(tk); assert(n>=2,'No complete stretch map')
  for i=0,n-1 do local rv,d,s=r.GetTakeStretchMarker(tk,i); assert(rv>=0); m.points[#m.points+1]={d=d,s=s-m.off,z=r.GetTakeStretchMarkerSlope(tk,i)} end
  m.len=m.points[n].s
  assert(math.abs(m.points[n].d-r.GetMediaItemInfo_Value(it,'D_LENGTH'))<.0001,'Map must include item end')
  mapCheck(m); storedMap=m; status='Copied '..n..' stretch markers.'
end
local function mapFolder()
  local v=r.GetExtState('FluidTempoMapper','MapFolder')
  return v~='' and v or r.GetResourcePath()
end
local function rememberMapFolder(path)
  local folder=path:match('^(.*)[/\\][^/\\]+$')
  if folder then r.SetExtState('FluidTempoMapper','MapFolder',folder,true) end
end
local function saveMap()
  assert(storedMap,'Copy or load a map first')
  local ok,path
  if r.JS_Dialog_BrowseForSaveFile then
    local rv; rv,path=r.JS_Dialog_BrowseForSaveFile('Save stretch map',mapFolder(),'StretchMap.ftm','Fluid tempo maps (*.ftm)\0*.ftm\0All files (*.*)\0*.*\0')
    ok=rv==1
  else
    ok,path=r.GetUserInputs('Save stretch map (install js_ReaScriptAPI for browsing)',1,'Full file path,extrawidth=300',mapFolder()..'/StretchMap.ftm')
  end
  if not ok or not path or path=='' then return end
  if not path:lower():match('%.ftm$') then path=path..'.ftm' end
  local existing=io.open(path,'r'); if existing then existing:close(); if r.MB('Overwrite existing map?','Fluid Tempo Mapper',4)~=6 then return end end
  local m=storedMap; local lines={string.format('FTM1 %.17g %.17g %.17g %.17g %d',m.bpm,m.len,m.off,m.full,#m.points)}
  for _,p in ipairs(m.points) do lines[#lines+1]=string.format('%.17g %.17g %.17g',p.d,p.s,p.z) end
  local f=assert(io.open(path,'w')); local wrote,err=f:write(table.concat(lines,'\n'),'\n'); local closed=f:close(); assert(wrote and closed,err or 'Write failed'); rememberMapFolder(path); status='Stretch map saved.'
end
local function loadMap()
  local ok,path=r.GetUserFileNameForRead(mapFolder()..'/','Load stretch map','ftm'); if not ok then return end
  local f=assert(io.open(path,'r')); local data=f:read(12000001); f:close(); assert(data and #data<=12000000,'Map too large')
  local tokens={}; for t in data:gmatch('%S+') do tokens[#tokens+1]=t end
  assert(tokens[1]=='FTM1','Unknown map format'); local n=tonumber(tokens[6]); assert(n and n>=2 and n<=100000 and n%1==0 and #tokens==6+3*n,'Invalid map size')
  local m={bpm=tonumber(tokens[2]),len=tonumber(tokens[3]),off=tonumber(tokens[4]),full=tonumber(tokens[5]),points={}}
  for i=1,n do local j=7+(i-1)*3; m.points[i]={d=tonumber(tokens[j]),s=tonumber(tokens[j+1]),z=tonumber(tokens[j+2])} end
  mapCheck(m); storedMap=m; rememberMapFolder(path); status='Loaded '..n..' stretch markers.'
end
local function applyStored(tracks)
  local m=assert(storedMap,'Copy or load a map first'); mapCheck(m)
  assert(r.GetPlayStateEx(project)==0 and r.CountTempoTimeSigMarkers(project)==0,'Stop transport; use fixed project tempo')
  local num,den,pb=r.TimeMap_GetTimeSigAtTime(project,0); assert(num==4 and den==4 and pb>=30 and pb<=300,'Use 4/4 at 30-300 BPM')
  local scale=m.bpm/pb; local targets,skipped={},0
  local reports,minor={},0
  local last=m.points[#m.points]; local first=m.points[1]
  local diagnostics={string.format('MAP: BPM %.6f; target BPM %.6f\nOriginal span %.9f s; source length %.9f s; offset %.9f s\nFirst marker: dest %.9f / source %.9f\nLast marker: dest %.9f / source %.9f\nMarkers: %d',m.bpm,pb,m.len,m.full,m.off,first.d,first.s,last.d,last.s,#m.points)}
  local function consider(it)
    local tk=r.GetActiveTake(it)
    local name=tk and r.GetTakeName(tk) or '(no take)'
    local function reject(reason) skipped=skipped+1; reports[#reports+1]=name..': '..reason; diagnostics[#diagnostics+1]='REJECTED: '..reason end
    if tk and not r.TakeIsMIDI(tk) then
      local src=r.GetMediaItemTake_Source(tk)
      local full,qn=r.GetMediaSourceLength(src)
      local len=r.GetMediaItemInfo_Value(it,'D_LENGTH')
      local off=r.GetMediaItemTakeInfo_Value(tk,'D_STARTOFFS')
      local rate=r.GetMediaItemTakeInfo_Value(tk,'D_PLAYRATE')
      diagnostics[#diagnostics+1]=string.format('\nTARGET: %s\nSource %.9f s (QN=%s); item %.9f s\nOffset %.9f s; rate %.9f; loop flag %s\nPosition %.9f s; timebase %s; markers %d\nItem minus map span %.3f ms\nSource minus map source %.3f ms\nOffset + item - source %.3f ms\nOffset + item * rate - source %.3f ms',name,full,tostring(qn),len,off,rate,tostring(r.GetMediaItemInfo_Value(it,'B_LOOPSRC')),r.GetMediaItemInfo_Value(it,'D_POSITION'),tostring(r.GetMediaItemInfo_Value(it,'C_BEATATTACHMODE')),r.GetTakeNumStretchMarkers(tk),(len-m.len)*1000,(full-m.full)*1000,(off+len-full)*1000,(off+len*rate-full)*1000)
    else diagnostics[#diagnostics+1]='\nTARGET: '..name end
    if not tk or r.TakeIsMIDI(tk) then return reject('Not an audio take') end
    if r.GetMediaItemInfo_Value(it,'C_LOCK')~=0 then return reject('Locked item') end
    if math.abs(r.GetMediaItemTakeInfo_Value(tk,'D_PLAYRATE')-1)>1e-8 then return reject('Playback rate is not 1') end
    if r.GetTakeNumStretchMarkers(tk)>0 then return reject('Existing stretch markers') end
    local src=r.GetMediaItemTake_Source(tk); local full,qn=r.GetMediaSourceLength(src); local off=r.GetMediaItemTakeInfo_Value(tk,'D_STARTOFFS')
    local len=r.GetMediaItemInfo_Value(it,'D_LENGTH')
    if qn or r.GetMediaSourceParent(src) or off<0 then return reject('Unsupported source or offset') end
    local overrun=math.max(0,off+len-full)
    if full<=off or len<=0 then return reject('Invalid source duration') end
    if overrun>.05 or (overrun>.002 and r.GetMediaItemInfo_Value(it,'B_LOOPSRC')~=0) then
      return reject(string.format('Item extends beyond source by %.3f ms (loop enabled or exceeds 50 ms limit)',overrun*1000))
    end
    local delta=math.abs(len-m.len)
    local sourceDelta=math.min(math.max(math.abs(off-m.off),math.abs(full-m.full)),math.max(math.abs(off),math.abs(full-m.len)))
    local detail=string.format('item %.6f vs %.6f s; source %.6f vs %.6f s; offset %.6f vs %.6f s',len,m.len,full,m.full,off,m.off)
    if delta>.05 or sourceDelta>.05 or off+m.len>full+.05 then return reject('Timing mismatch: '..detail) end
    if delta>.002 or sourceDelta>.002 or off+m.len>full+.001 or overrun>.002 then minor=minor+1; reports[#reports+1]=name..': minor mismatch: '..detail..string.format('; source overrun %.3f ms',overrun*1000) end
    local ok,backup=r.GetItemStateChunk(it,'',false); assert(ok,'Cannot back up item'); targets[#targets+1]={it=it,tk=tk,off=off,backup=backup,len=math.min(len,full-off)}
  end
  if tracks then for i=0,r.CountSelectedTracks(project)-1 do local tr=r.GetSelectedTrack(project,i); for j=0,r.CountTrackMediaItems(tr)-1 do consider(r.GetTrackMediaItem(tr,j)) end end else for i=0,r.CountSelectedMediaItems(project)-1 do consider(r.GetSelectedMediaItem(project,i)) end end
  r.ShowConsoleMsg('\n=== Fluid Tempo Mapper v1.1.3 diagnostics ===\n'..table.concat(diagnostics,'\n')..'\n=== End diagnostics ===\n')
  if #reports>0 then r.MB(table.concat(reports,'\n'):sub(1,12000),'Stretch map compatibility',0) end
  assert(#targets>0,'No compatible unwarped targets (see diagnostics)')
  if minor>0 and r.MB('Allow minor timing differences up to 50 ms? Only use for the same recording. Source positions will be scaled to fit the target item. Check sync by ear.','Fluid Tempo Mapper',4)~=6 then return end
  if r.MB(string.format('Apply map to %d items at %.3f BPM?\n%d skipped. Item starts stay in place. Align stems before applying.\nConfirm these are the same recording timing.',#targets,pb,skipped),'Fluid Tempo Mapper',4)~=6 then return end
  r.Undo_BeginBlock2(project); r.PreventUIRefresh(1)
  local ok,err=pcall(function()
    for _,t in ipairs(targets) do
      assert(r.SetMediaItemInfo_Value(t.it,'C_BEATATTACHMODE',0)); assert(r.SetMediaItemInfo_Value(t.it,'B_LOOPSRC',0)); assert(r.SetMediaItemInfo_Value(t.it,'D_LENGTH',m.points[#m.points].d*scale)); assert(r.SetMediaItemTakeInfo_Value(t.tk,'B_PPITCH',1))
      for _,p in ipairs(m.points) do assert(r.SetTakeStretchMarker(t.tk,-1,p.d*scale,t.off+p.s*t.len/m.len)>=0,'Marker insertion failed') end
      for i,p in ipairs(m.points) do assert(r.SetTakeStretchMarkerSlope(t.tk,i-1,p.z),'Slope insertion failed'); local rv,d,s=r.GetTakeStretchMarker(t.tk,i-1); assert(rv>=0 and math.abs(d-p.d*scale)<.0001 and math.abs(s-t.off-p.s*t.len/m.len)<.0001,'Marker verification failed') end
      r.UpdateItemInProject(t.it)
    end
  end)
  local restored=true; if not ok then for _,t in ipairs(targets) do if not r.SetItemStateChunk(t.it,t.backup,false) then restored=false end end end
  r.PreventUIRefresh(-1); r.Undo_EndBlock2(project,'Fluid Tempo Mapper: apply stored map',-1); r.UpdateArrange()
  status=ok and string.format('Applied map to %d items | %d skipped.',#targets,skipped) or ('Map failed: '..tostring(err)..(restored and ' | restored' or ' | use Ctrl+Z'))
end
local function mapMenu()
  stopPreview()
  if r.EnumProjects(-1,'')~=project then status='Project changed; reopen script.'; return end
  gfx.x=gfx.mouse_x; gfx.y=gfx.mouse_y
  local choice=gfx.showmenu('Copy map from selected item|Save map to file|Load map from file|Apply map to selected items|Apply map to selected tracks')
  local actions={copyMap,saveMap,loadMap,function() applyStored(false) end,function() applyStored(true) end}
  if actions[choice] then local ok,err=pcall(actions[choice]); if not ok then status=tostring(err):gsub('^.-:%d+: ','') end end
end

gfx.init('Fluid Tempo Mapper | v1.1.3',760,1060)
local last=0
local function zoom(factor,mouseFraction)
  local cursor=preview and (r.GetPlayPositionEx(project)-start) or seek
  local useHead=zoomMode=='Playhead' or (zoomMode=='Auto' and positioned)
  local f=useHead and .5 or mouseFraction or .5
  local t=useHead and cursor or view+f*span
  span=math.max(.01,math.min(duration,span*factor)); view=math.max(0,math.min(t-f*span,duration-span))
end
local function highPeaks(w)
  local key=string.format('%.8f/%.8f/%d/%.8f',view,span,w,pos)
  if waveCache.key==key then return waveCache.values end
  if not sameAudio() then return nil end
  local accessor=r.CreateTakeAudioAccessor(take); if not accessor then return nil end
  local readStart=r.GetAudioAccessorStartTime(accessor)
  local readEnd=r.GetAudioAccessorEndTime(accessor)
  waveDebug=string.format('Item %.3f | accessor %.3f - %.3f | read %.3f',pos,readStart,readEnd,readStart+view)
  local fs=48000; local n=math.ceil(span*fs); local values={}; local data=r.new_array(math.min(n,48000)*2)
  local ok=pcall(function()
    for off=0,n-1,48000 do
      local count=math.min(48000,n-off); data.clear()
      local result=r.GetAudioAccessorSamples(accessor,fs,2,readStart+view+off/fs,count,data)
      if result<0 then error('read') end
      for i=0,count-1 do local j=math.min(w-1,math.floor((off+i)/fs/span*w)); values[j]=math.max(values[j] or 0,math.abs(data[i*2+1] or 0),math.abs(data[i*2+2] or 0)) end
    end
  end)
  r.DestroyAudioAccessor(accessor); if not ok then return nil end
  waveCache={key=key,values=values}; return values
end
local function text(x,y,s,size) gfx.setfont(1,'Arial',size or 16); gfx.x=x; gfx.y=y; gfx.set(0.88,0.91,0.93,1); gfx.drawstr(s) end
local function button(x,y,w,h,label,fn,click)
  gfx.set(0.12,0.32,0.34,1); gfx.rect(x,y,w,h,1); text(x+9,y+8,label,15)
  if click and gfx.mouse_x>=x and gfx.mouse_x<x+w and gfx.mouse_y>=y and gfx.mouse_y<y+h then fn() end
end
-- Percussive onset detection. The spectrum is grouped into musical bands, the
-- sustained part of every band (its running median over ~300 ms) is removed,
-- and only what rises above it is counted. Comparing against neighbouring
-- bands stops vibrato and slides from looking like hits.
-- Works in short slices so REAPER stays responsive. This is deliberately not a
-- coroutine: GetAudioAccessorSamples returns nil inside one in REAPER.
local hpssEnv, analysisMode = nil, 'mix'
local guide, guideEnv
local hybridBlend=0.5
local function luaFFT(N)
  local bits=math.floor(math.log(N,2)+.5)
  local rev,cs,sn={},{},{}
  for j=0,N-1 do
    local x,y=j,0; for _=1,bits do y=y*2+x%2; x=x//2 end; rev[j]=y
    cs[j]=math.cos(-2*math.pi*j/N); sn[j]=math.sin(-2*math.pi*j/N)
  end
  return function(z) -- z: 1-based interleaved complex table, transformed in place
    local re,im={},{}
    for j=0,N-1 do re[rev[j]]=z[2*j+1]; im[rev[j]]=z[2*j+2] end
    local size=2
    while size<=N do
      local half=size//2; local stride=N//size
      for base=0,N-1,size do for j=0,half-1 do
        local u,v=base+j,base+j+half; local c,d=cs[j*stride],sn[j*stride]
        local x,y=re[v]*c-im[v]*d,re[v]*d+im[v]*c
        re[v],im[v]=re[u]-x,im[u]-y; re[u],im[u]=re[u]+x,im[u]+y
      end end
      size=size*2
    end
    for j=0,N-1 do z[2*j+1]=re[j]; z[2*j+2]=im[j] end
    return z
  end
end
-- Returns spectrum(data,offset): windowed FFT of N stereo frames starting at
-- the given 1-based position. Uses REAPER's native FFT after checking it
-- against the Lua version; otherwise falls back to Lua (slower, same result).
local function makeSpectrum(N)
  local window={}
  for j=0,N-1 do local w=.5-.5*math.cos(2*math.pi*j/(N-1)); window[2*j+1]=w; window[2*j+2]=w end
  local slow=luaFFT(N)
  local function fallback(data,at)
    local z={}; for j=1,2*N do z[j]=data[at+j-1]*window[j] end
    return slow(z)
  end
  local ok,native=pcall(function()
    local w=r.new_array(2*N); for j=1,2*N do w[j]=window[j] end
    local work=r.new_array(2*N)
    local function run(data,at)
      work.copy(data,at,2*N,1); work.multiply(w,1,2*N,1); work.fft(N,true)
      return work.table(1,2*N)
    end
    local test=r.new_array(2*N+6)
    for j=1,2*N+6 do test[j]=math.sin(j*j*.37)*.5+math.cos(j*.11)*.3 end
    local a,b=run(test,7),fallback(test,7)
    for k=1,N-1 do
      -- Either transform direction is fine: only bin pair k and N-k is used.
      local u,v=2*k+1,2*(N-k)+1
      local x=a[u]^2+a[u+1]^2+a[v]^2+a[v+1]^2; local y=b[u]^2+b[u+1]^2+b[v]^2+b[v+1]^2
      assert(math.abs(x-y)<=1e-4*(1+y))
    end
    return run
  end)
  return ok and native or fallback
end
-- Returns a function to call repeatedly with a deadline; it returns the
-- finished envelope once done, or nil plus progress (0-1) while working.
local function percussiveEnvelope(a,shift)
  local fs,N,step=24000,1024,240
  local total=#fullEnv
  local spectrum=makeSpectrum(N)
  -- Twelve bands per octave, 40 Hz to 11.5 kHz.
  local edges={}
  for j=0,200 do
    local bin=math.floor(40*2^(j/12)/(fs/N)+.5)
    if bin>N//2-1 or 40*2^(j/12)>11520*2^(1/12) then break end
    if bin~=edges[#edges] then edges[#edges+1]=bin end
  end
  local B=#edges-1
  local loudest=0; for _,v in ipairs(peaks) do loudest=math.max(loudest,v) end
  local gain=.9/math.max(1e-4,loudest)*math.sqrt(.5)
  local H=15 -- frames either side in the running median
  local sorted={} -- per band: ascending values currently in the window
  for b=1,B do sorted[b]={} end
  local frames,out,last={},{},nil
  local function emit(i)
    local f=frames[i]; local level={}; local flux=0
    for b=1,B do
      local q=sorted[b]; local n=#q
      local h=n%2==1 and q[n//2+1] or .5*(q[n//2]+q[n//2+1])
      local v=f[b]-h; level[b]=v>0 and math.log(1+10*v,10) or 0
    end
    if last then
      for b=1,B do
        local ref=last[b]
        local x=last[b-1]; if x and x>ref then ref=x end
        x=last[b+1]; if x and x>ref then ref=x end
        local rise=level[b]-ref; if rise>0 then flux=flux+rise end
      end
    end
    last=level; out[i]=flux
  end
  local function insert(f)
    for b=1,B do
      local q,v=sorted[b],f[b]; local j=#q
      while j>0 and q[j]>v do q[j+1]=q[j]; j=j-1 end
      q[j+1]=v
    end
  end
  local function remove(f)
    for b=1,B do
      local q,v=sorted[b],f[b]; local n=#q; local lo,hi=1,n
      while lo<hi do local m=(lo+hi)//2; if q[m]<v then lo=m+1 else hi=m end end
      for j=lo,n do q[j]=q[j+1] end
    end
  end
  -- Frame centres sit 7.5 ms early to cancel the detector's early response.
  local readStart=r.GetAudioAccessorStartTime(a)+shift
  local lead=step//2-N//2-180
  local block=100
  local data=r.new_array((block*step+N)*2)
  local first,c,count=1,0,0
  local function readBlock()
    assert(not r.AudioAccessorStateChanged(a),'Audio changed during analysis; try again.')
    count=math.min(block,total-first+1)
    local want=count*step+N
    data.clear()
    -- Never read before the item start: pad that part with silence.
    local from=(first-1)*step+lead; local t=readStart+from/fs
    local skip=math.min(want,math.max(0,math.ceil((r.GetAudioAccessorStartTime(a)-t)*fs-1e-6)))
    if skip<want then
      if skip==0 then
        assert(r.GetAudioAccessorSamples(a,fs,2,t,want,data)>=0,'Audio read failed')
      else
        local part=r.new_array((want-skip)*2); part.clear()
        assert(r.GetAudioAccessorSamples(a,fs,2,t+skip/fs,want-skip,part)>=0,'Audio read failed')
        for j=1,(want-skip)*2 do data[skip*2+j]=part[j] end
      end
    end
  end
  local function frame()
    local z=spectrum(data,c*step*2+1); local f={}
    for b=1,B do
      local sum=0
      for k=edges[b],edges[b+1]-1 do
        local u,v=2*k+1,2*(N-k)+1
        sum=sum+math.sqrt(z[u]^2+z[u+1]^2+z[v]^2+z[v+1]^2)
      end
      f[b]=sum*gain*math.sqrt(.5)
    end
    local i=first+c; frames[i]=f; insert(f)
    if i>2*H+1 then remove(frames[i-2*H-1]); frames[i-2*H-1]=nil end
    if i>H then emit(i-H) end
  end
  local function finish()
    for i=math.max(1,total-H+1),total do
      if i-H-1>=1 and frames[i-H-1] then remove(frames[i-H-1]); frames[i-H-1]=nil end
      emit(i)
    end
    -- Match the original onset envelope's mean scale for tracker thresholds.
    local x,y=0,0; for i=1,total do x=x+fullEnv[i]; y=y+out[i] end
    assert(y>1e-9,'No percussive signal detected.')
    for i=1,total do out[i]=out[i]*x/y end
    return out
  end
  return function(deadline)
    while first<=total do
      if c==0 then readBlock() end
      frame(); c=c+1
      if c>=count then first=first+block; c=0 end
      if r.time_precise()>=deadline then return nil,math.min(1,(first+c)/total) end
    end
    return finish()
  end
end
local function startPercussive(value,mode,source)
  if not sameAudio() then status='Audio changed; rerun script.'; return end
  if source and not (valid(source.item,'MediaItem*') and r.GetActiveTake(source.item)==source.take) then status='Drum stem item no longer available.'; return end
  local a=r.CreateTakeAudioAccessor(source and source.take or take)
  if not a then status='Cannot open audio accessor.'; return end
  local ok,step=pcall(percussiveEnvelope,a,source and source.offset or 0)
  if not ok then r.DestroyAudioAccessor(a); status=tostring(step); return end
  job={acc=a,step=step,value=value,mode=mode,progress=0}
  status=(source and 'Reading drum stem' or 'Finding drum hits')..' in the background - REAPER stays usable.'
end
local function changeFocus(value,mode)
  if acc or not bpm then return end
  if job then status='Percussive analysis is still running.'; return end
  if mode=='guide' and not guideEnv then return startPercussive(value,mode,guide) end
  if (mode=='hpss' or (mode=='hybrid' and value>0)) and not hpssEnv then return startPercussive(value,mode) end
  stopPreview()
  local oldEnv,oldBpm,oldAlternatives,oldStatus=env,bpm,alternatives,status
  local candidate={}
  if mode=='hpss' then
    candidate=hpssEnv
  elseif mode=='guide' then
    candidate=guideEnv
  elseif mode=='hybrid' then
    -- Blend the exact 60% Drum Focus envelope with cached HPSS flux.
    for i=1,#fullEnv do
      local d=fullEnv[i]*0.4+drumEnv[i]*0.6
      candidate[i]=value==0 and d or d*(1-value)+hpssEnv[i]*value
    end
  else
    for i=1,#fullEnv do candidate[i]=fullEnv[i]*(1-value)+drumEnv[i]*value end
  end
  env=candidate; alternatives={}
  local ok,err=pcall(estimate)
  if not ok then env,bpm,alternatives,status=oldEnv,oldBpm,oldAlternatives,oldStatus; status=tostring(err); return end
  analysisMode=mode; if mode=='hybrid' then hybridBlend=value; focus=0 else focus=value end; originalBPM=bpm; proposal=nil; anchor=nil; gridBPM=nil
  fluid=nil; fluidKey=nil; extraAnchors={}; relax={}; anchorKey=nil
  align(); status=tempoNote or 'Analysis updated; verify by ear.'
end
-- Take onsets from an isolated drum stem while mapping the analysed item.
local function pickGuide()
  if r.CountSelectedMediaItems(project)~=1 then status='Select only the drum stem item in REAPER first.'; return end
  local it=r.GetSelectedMediaItem(project,0); local tk=r.GetActiveTake(it)
  if it==item then status='Select the drum stem item (not the analysed item) first.'; return end
  if not tk or r.TakeIsMIDI(tk) then status='The drum stem must be an audio item.'; return end
  if not sameAudio() then status='Audio changed; rerun.'; return end
  refreshPosition()
  local p=r.GetMediaItemInfo_Value(it,'D_POSITION'); local l=r.GetMediaItemInfo_Value(it,'D_LENGTH')
  local overlap=math.min(p+l,pos+duration)-math.max(p,pos)
  if overlap<duration*.5 then status='Line the drum stem up under the analysed item first.'; return end
  guide={item=it,take=tk,offset=pos-p}; guideEnv=nil
  changeFocus(0,'guide')
end
-- Run the background analysis for a few milliseconds per screen refresh.
local function tickJob()
  if not job then return end
  local current=job
  local ok,result,progress=pcall(current.step,r.time_precise()+.030)
  if ok and not result then current.progress=progress; return end
  cancelJob()
  if not ok then status=tostring(result):gsub('^.-:%d+: ',''); return end
  if current.mode=='guide' then guideEnv=result else hpssEnv=result end
  changeFocus(current.value,current.mode)
end
local function loop()
  local key=gfx.getchar()
  if key<0 then stopPreview(); release(); return end
  local down=gfx.mouse_cap&1; local click=down==1 and last==0; last=down
  if acc then
    local ok,err=pcall(function()
      if not r.ValidatePtr2(0,take,'MediaItem_Take*') or r.AudioAccessorStateChanged(acc) then error('Audio changed during analysis; rerun script.') end
      for i=1,3 do local n=math.min(chunk,math.floor(duration*sr)-offset); if n<=0 then release(); estimate(); originalBPM=bpm; break end; consume(n) end
    end)
    if not ok then release(); status=tostring(err) end
  end
  gfx.set(0.08,0.10,0.13,1); gfx.rect(0,0,gfx.w,gfx.h,1)
  text(16,12,'FLUID TEMPO MAPPER',23); text(16,44,'v1.1.3 | BPM: first 180s | Fluid: full item',15)
  text(16,70,status,15)
  if acc then gfx.set(0.1,0.7,0.65,1); gfx.rect(16,104,520*math.min(1,offset/(duration*sr)),10,1); text(16,125,string.format('%.0f%%',100*offset/(duration*sr))) end
  tickJob()
  if job then gfx.set(0.1,0.7,0.65,1); gfx.rect(16,92,728*math.min(1,job.progress),4,1) end
  button(530,875,214,30,'Stretch Map Menu',mapMenu,click)
  if bpm then
    if not preview and sameAudio() then
      refreshPosition()
      if sync and both then
        local c=r.GetCursorPositionEx(project)
        if lastCursor==nil or math.abs(c-lastCursor)>1e-7 then
          seek=math.max(0,math.min(duration,c-start)); positioned=true
          if seek<view or seek>view+span then view=math.max(0,math.min(duration-span,seek-span/2)) end
        end
        lastCursor=c
      end
    end
    if preview and scroll then
      local t=r.GetPlayPositionEx(project)-start
      if t<view or t>view+span*.85 then view=math.max(0,math.min(duration-span,t-span*.15)) end
    end
    if gridBPM~=bpm then align() end
    if key==32 then if preview then stopPreview() else playAt(seek) end end
    text(16,96,string.format('%.2f BPM',bpm),36)
    button(16,145,75,34,'Half',function() bpm=bpm/2 end,click)
    button(99,145,75,34,'Double',function() bpm=bpm*2 end,click)
    button(182,145,100,34,'Edit BPM',function() local ok,s=r.GetUserInputs('Manual BPM',1,'BPM:',tostring(bpm)); local v=tonumber(s); if ok and v and v>=1 and v<=960 then bpm=v end end,click)
    text(16,190,'Other candidates (click to select):',15)
    for i,c in ipairs(alternatives) do button(16+(i-1)*130,213,120,32,string.format('%.2f',c.b),function() bpm=c.b end,click) end
    button(16,260,190,34,'Apply project BPM',function() if bpm>=1 and bpm<=960 then if activeFluid() then status="Select Fixed Grid first or Apply Fluid Map." else apply(false) end else status='BPM out of range.' end end,click)
    button(435,260,205,34,job and string.format('Cancel analysis (%d%%)',math.floor(job.progress*100)) or analysisMode=='guide' and 'Drum Stem Guide...' or analysisMode=='hybrid' and string.format('Hybrid: %d%% HPSS',math.floor(hybridBlend*100+.5)) or analysisMode=='hpss' and 'HPSS / Analysis...' or (focus==0 and 'Full Mix / Focus...' or string.format('Drum Focus: %d%%',math.floor(focus*100+.5))),function()
      if job then cancelJob(); status='Percussive analysis cancelled.'; return end
      gfx.x=gfx.mouse_x; gfx.y=gfx.mouse_y
      local choice=gfx.showmenu('Full Mix|Drum Focus (adjustable)|HPSS (percussive)|Hybrid (adjustable)|Use selected item as drum stem guide||'..(classicTracker and '' or '!')..'Whole-song beat tracking')
      if choice==1 then changeFocus(0,'mix')
      elseif choice==2 then
        local ok,v=r.GetUserInputs('Drum Focus',1,'Strength 0-100 (%):',tostring(focus>0 and math.floor(focus*100+.5) or 60))
        local n=tonumber(v); if ok and n and n>=0 and n<=100 and n%1==0 then changeFocus(n/100,n==0 and 'mix' or 'focus') elseif ok then status='Enter a whole number from 0 to 100.' end
      elseif choice==3 then changeFocus(0,'hpss')
      elseif choice==4 then
        local ok,v=r.GetUserInputs('Hybrid analysis',1,'HPSS blend 0-100 (%):',tostring(math.floor(hybridBlend*100+.5)))
        local n=tonumber(v); if ok and n and n>=0 and n<=100 and n%1==0 then changeFocus(n/100,'hybrid') elseif ok then status='Enter a whole number from 0 to 100.' end
      elseif choice==5 then pickGuide()
      elseif choice==6 then
        stopPreview(); classicTracker=not classicTracker; fluid=nil
        r.SetExtState('FTM','tracker',classicTracker and 'classic' or 'song',true)
        status=classicTracker and 'v1.0 beat tracking selected; analyse again.' or 'Whole-song beat tracking selected; analyse again.'
      end
    end,click)
    local period=60/bpm
    local x,y,w,h=16,340,728,125
    span=math.min(span,duration); view=math.max(0,math.min(view,duration-span))
    local wheel=gfx.mouse_wheel; gfx.mouse_wheel=0
    if wheel~=0 and gfx.mouse_x>=x and gfx.mouse_x<x+w and gfx.mouse_y>=y and gfx.mouse_y<y+h then
      zoom(2^(-wheel/120),(gfx.mouse_x-x)/w)
    end
    gfx.set(.045,.065,.08,1); gfx.rect(x,y,w,h,1)
    gfx.set(.12,.65,.62,1)
    local detailed=span<12 and highPeaks(w) or nil
    text(16,770,span<12 and waveDebug or string.format("Cached peaks | initial accessor %.3f | view %.3f",accessorStart,view),14)
    for j=0,w-1 do
      local a=math.max(1,math.floor((view+j/w*span)*100)+1)
      local z=math.min(#peaks,math.max(a,math.ceil((view+(j+1)/w*span)*100))); local v=0
      for k=a,z do v=math.max(v,peaks[k] or 0) end
      if detailed then v=detailed[j] or 0 end
      local hh=math.min(1,v)*h*.48; gfx.line(x+j,y+h/2-hh,x+j,y+h/2+hh)
    end
    local fg=activeFluid()
    if fg then
      for _,b in ipairs(fg.grid) do
        if b.t>=view and b.t<view+span then
          local px=x+(b.t-view)/span*w
          if b.k%meter==0 then gfx.set(1,.75,.25,1) else gfx.set(.65,.85,.88,.75) end
          gfx.line(px,y,px,y+h)
        end
      end
    else
    for k=math.floor((view-phase)/period),math.ceil((view+span-phase)/period) do
      local px=x+(phase+k*period-view)/span*w
      if px>=x and px<x+w then
        if (k-bar)%meter==0 then gfx.set(1,.75,.25,1) else gfx.set(.65,.85,.88,.75) end
        if math.abs((phase+k*period-base())/(period*meter*4)-math.floor((phase+k*period-base())/(period*meter*4)+.5))<1e-6 then gfx.set(1,.75,.25,1); gfx.rect(px-1,y,3,h,1) else gfx.line(px,y,px,y+h) end
      end
    end
    end
    if fg and anchorKey==fixedKey() then
      for _,at in ipairs(extraAnchors) do
        if at>=view and at<view+span then local px=x+(at-view)/span*w; if relax[at]~=nil then gfx.set(1,.55,.15,1) else gfx.set(.3,1,.45,1) end; gfx.rect(px-1,y,3,h,1) end
      end
    end
    if click and gfx.mouse_x>=x and gfx.mouse_x<x+w and gfx.mouse_y>=y and gfx.mouse_y<y+h then
      local t=view+(gfx.mouse_x-x)/w*span; seek=t; positioned=true; if preview then playAt(t) elseif sync then r.SetEditCurPos2(project,start+t,false,false) end
    end
    text(16,310,string.format('Grid: %.3f s | bar offset %d | %.3f - %.3f s',phase,bar+1,view,view+span),15)
    button(16,478,80,30,'- 10 ms',function() lockGrid((anchor or (phase+bar*period))-.01) end,click)
    button(101,478,80,30,'+ 10 ms',function() lockGrid((anchor or (phase+bar*period))+.01) end,click)
    button(186,478,100,30,'Next beat 1',function() lockGrid((anchor or (phase+bar*period))+period) end,click)
    button(291,478,75,30,'Auto',function() anchor=nil; align() end,click)
    button(371,478,65,30,'Prev',function() view=view-span*.75 end,click)
    button(441,478,65,30,'Next',function() view=view+span*.75 end,click)
    button(511,478,65,30,'Zoom +',function() zoom(.5) end,click)
    button(581,478,65,30,'Zoom -',function() zoom(2) end,click)
    local cursor=preview and (r.GetPlayPositionEx(project)-start) or seek
    if cursor>=view and cursor<=view+span then gfx.set(1,1,1,1); local px=x+(cursor-view)/span*w; gfx.line(px,y,px,y+h) end
    text(16,520,'Click: seek | Wheel: zoom | Space: play/stop | Gold: beat 1',15)
    button(460,145,130,34,'Set Downbeat',function() if preview then seek=r.GetPlayPositionEx(project)-start; stopPreview() end; positioned=true; lockGrid(seek); status=string.format('Downbeat locked at %.3f s',seek) end,click)
    button(600,145,144,34,'Re-analyse',function() stopPreview(); refineAnchored() end,click)
    if anchor then text(460,105,string.format('Locked: %.3f s',anchor),15) end
    button(16,550,90,32,preview and 'Stop' or 'Play',function() if preview then stopPreview() else playAt(seek) end end,click)
    button(112,550,70,32,'Stop',stopPreview,click)
    button(188,550,110,32,clickOn and 'Click ON' or 'Click OFF',function() clickOn=not clickOn end,click)
    button(304,550,110,32,loopOn and 'Loop ON' or 'Loop OFF',function() loopOn=not loopOn end,click)
    text(430,558,string.format('Position %.3f s',cursor),15)
    button(16,590,35,30,'-',function() clickVol=math.max(0,clickVol-.1) end,click)
    text(58,598,string.format('Click %d%%',math.floor(clickVol*100+.5)),15)
    button(150,590,35,30,'+',function() clickVol=math.min(1,clickVol+.1) end,click)
    button(210,590,35,30,'-',function() musicVol=math.max(0,musicVol-.1) end,click)
    text(252,598,string.format('Audio %d%%',math.floor(musicVol*100+.5)),15)
    button(350,590,35,30,'+',function() musicVol=math.min(1,musicVol+.1) end,click)
    button(16,630,155,30,'Zoom: '..zoomMode,function() zoomMode=zoomMode=='Auto' and 'Mouse' or zoomMode=='Mouse' and 'Playhead' or 'Auto'; r.SetExtState('FTM','zoom',zoomMode,true) end,click)
    button(180,630,170,30,sync and (both and 'Sync: Both' or 'Sync: To REAPER') or 'Sync: Off',function() if not sync then sync=true; both=false elseif not both then both=true else sync=false; both=false end; lastCursor=nil; r.SetExtState('FTM','sync',sync and '1' or '0',true); r.SetExtState('FTM','both',both and '1' or '0',true) end,click)
    button(360,630,100,30,'Meter '..meter..'/4',function() meter=meter==4 and 3 or 4; align() end,click)
    button(470,630,130,30,'Restore BPM',function() bpm=originalBPM; proposal=nil; align() end,click)
    if proposal then button(610,630,130,30,'Use '..string.format('%.2f',proposal),function() bpm=proposal; proposal=nil; align() end,click) end
    button(16,670,110,30,'Prev beat',function() lockGrid(base()-60/bpm) end,click)
    button(132,670,110,30,'Next beat',function() lockGrid(base()+60/bpm) end,click)
    button(248,670,110,30,'Prev bar',function() lockGrid(base()-meter*60/bpm) end,click)
    button(364,670,110,30,'Next bar',function() lockGrid(base()+meter*60/bpm) end,click)
    button(480,670,160,30,scroll and 'Auto-scroll ON' or 'Auto-scroll OFF',function() scroll=not scroll; r.SetExtState('FTM','scroll',scroll and '1' or '0',true) end,click)
    text(16,714,'Preview uses project transport; other tracks may be audible.',15)
    text(16,738,string.format('Audio %.2fs | rate %.4f | BPM scan %.2fs | tempo markers %d',duration,rate,fixedDuration,r.CountTempoTimeSigMarkers(project)),14)
    if gridBPM~=bpm then align() end
    button(16,800,205,34,'Analyse Fluid Tempo',analyseFluid,click)
    button(230,800,160,34,'Apply Fluid Map',applyFluid,click)
    button(400,800,150,34,'Fixed Grid',function() stopPreview(); fluid=nil; status='Fixed grid restored.' end,click)
    button(16,875,280,30,ignoreIntro and 'Ignore intro: ON' or 'Ignore intro: OFF',function() stopPreview(); ignoreIntro=not ignoreIntro; fluid=nil; status='Intro option changed; analyse again.' end,click)
    button(310,875,210,30,forceFluid and 'Force Fluid: ON' or 'Force Fluid: OFF',function() stopPreview(); forceFluid=not forceFluid; fluid=nil; status='Fluid option changed; analyse again.' end,click)
    text(16,840,activeFluid() and 'FLUID GRID | bar-by-bar preview' or 'FIXED GRID | fluid analysis optional',15)
    button(16,920,225,30,'Add anchor at cursor',function()
      if not activeFluid() then status='Analyse Fluid Tempo first.'; return end
      local t=seek
      if t<=alignmentBase()+meter*60/bpm or t>=duration then status='Choose a later downbeat inside analysis range.'; return end
      if anchorKey~=fixedKey() then extraAnchors={}; relax={}; anchorKey=fixedKey() end
      for _,a in ipairs(extraAnchors) do if math.abs(a-t)<(relax[a]~=nil and .1 or meter*60/bpm) then status='Anchor too close to existing anchor.'; return end end
      extraAnchors[#extraAnchors+1]=t; table.sort(extraAnchors); analyseFluid()
    end,click)
    button(250,920,190,30,'Remove nearest anchor',function()
      if anchorKey~=fixedKey() or #extraAnchors==0 then status='No additional anchors.'; return end
      local idx=1; for i,a in ipairs(extraAnchors) do if math.abs(a-seek)<math.abs(extraAnchors[idx]-seek) then idx=i end end
      relax[extraAnchors[idx]]=nil; table.remove(extraAnchors,idx); analyseFluid()
    end,click)
    button(450,920,140,30,'Clear anchors',function() extraAnchors={}; relax={}; analyseFluid() end,click)
    text(600,928,tostring(anchorKey==fixedKey() and #extraAnchors or 0)..' anchors',14)
    button(16,960,225,30,'Add / edit Relax anchor',function()
      if not activeFluid() then status='Analyse Fluid Tempo first.'; return end
      local t=seek
      if t<=alignmentBase()+meter*60/bpm or t>=duration then status='Choose a later downbeat inside analysis range.'; return end
      if anchorKey~=fixedKey() then extraAnchors={}; relax={}; anchorKey=fixedKey() end
      local existing=false
      for _,a in ipairs(extraAnchors) do
        if math.abs(a-t)<.05 then t=a; existing=true; break end
      end
      local ok,value=r.GetUserInputs('Relax anchor',1,'Bars to next anchor (0=Auto)',tostring(relax[t] or 0))
      if not ok then return end
      local n=tonumber(value)
      if not n or n<0 or n>128 or n%1~=0 then status='Enter a whole bar count from 0 to 128.'; return end
      if not existing then
        for _,a in ipairs(extraAnchors) do if math.abs(a-t)<.1 then status='Anchor too close.'; return end end
        extraAnchors[#extraAnchors+1]=t; table.sort(extraAnchors)
      end
      relax[t]=n; analyseFluid()
    end,click)
    text(250,968,'Orange: relax until next anchor | 0 = Auto',14)
    button(16,1000,225,34,'Stretch to Fixed BPM',function() stretchFixed() end,click)
    button(250,1000,235,34,'Stretch Selected Tracks',function() stretchFixed('tracks') end,click)
    button(494,1000,250,34,'Stretch Selected Items',function() stretchFixed('items') end,click)
    tickPreview()
    button(215,260,210,34,'Apply BPM + align item',function() if bpm>=1 and bpm<=960 then if activeFluid() then status="Select Fixed Grid first or Apply Fluid Map." else apply(true) end end end,click)
  end
  button(650,260,95,34,'Close',function() closed=true end,click)
  gfx.update(); if not closed then r.defer(loop) else stopPreview(); release(); gfx.quit() end
end
loop()
