import {useState} from "react";
import {MAX_PARCEL_WEIGHT_KG,fmtKg,weightFields} from "../lib/gigRates";
import {inputCls} from "./ui";
export function WeightBreakdown({listing,className=""}) {
  const w=weightFields({normal:listing?.item_weight_kg,packaging:listing?.packaging_weight_kg,total:listing?.parcel_weight_kg,totalOnly:listing?.item_weight_kg==null});
  if(!w.parcel_weight_kg) return <p className={className}>Parcel weight not added yet.</p>;
  return <p className={className}><b>Parcel weight:</b> {w.item_weight_kg!=null?<>
    Normal {fmtKg(w.item_weight_kg)} + packaging {fmtKg(w.packaging_weight_kg)} = <b>total {fmtKg(w.parcel_weight_kg)}</b></>
    :<>Total <b>{fmtKg(w.parcel_weight_kg)}</b> (normal/packaging split not added)</>}
    <span className="block text-xs">GIG shipping price uses the total weight.</span></p>;
}
// Seller enters normal + packaging (total calculated), or total only.
// AI guess is placeholder UI only — no API, no invented guess.
export default function ParcelWeightField({value,onChange,disabled}) {
  const [ai,setAi]=useState(false); const f=weightFields(value||{});
  const set=(k,v)=>onChange({...value,[k]:v});
  const input=(label,k,ph)=> <label className="block text-sm font-semibold">{label}
    <input value={value?.[k]??""} disabled={disabled} inputMode="decimal" type="number" min="0" max={MAX_PARCEL_WEIGHT_KG} step="0.1" placeholder={ph}
      onChange={e=>set(k,e.target.value)} className={`${inputCls} mt-1`}/></label>;
  return <div className="space-y-2">
    <p className="text-sm font-semibold">Parcel weight (kg) — required for shipping</p>
    <label className="flex gap-2 text-sm"><input type="checkbox" checked={!!value?.totalOnly} disabled={disabled}
      onChange={e=>set("totalOnly",e.target.checked)}/> I only know the total weight</label>
    {value?.totalOnly?input("Total weight with packaging","total","e.g. 1.7")
      :<div className="grid grid-cols-2 gap-2">{input("Normal item weight","normal","e.g. 1.5")}{input("Packaging weight","packaging","e.g. 0.2")}</div>}
    <p className="rounded-xl bg-neutral-100 px-3 py-2 text-sm dark:bg-neutral-900">
      {f.parcel_weight_kg?(f.item_weight_kg!=null?<>Normal {fmtKg(f.item_weight_kg)} + packaging {fmtKg(f.packaging_weight_kg)} = <b>total {fmtKg(f.parcel_weight_kg)}</b>. Buyer and seller see this; GIG price uses total.</>:<>Total <b>{fmtKg(f.parcel_weight_kg)}</b> with packaging. Buyer and seller see this; GIG price uses total.</>)
      :"Enter normal + packaging weight, or tick total only. GIG price uses total weight."}</p>
    <button type="button" disabled={disabled} onClick={()=>setAi(!ai)} className="text-sm font-semibold text-brown">AI weight guess (optional, coming soon)</button>
    {ai&&<div className="rounded-xl border border-neutral-200 p-3 text-sm dark:border-neutral-800">
      <p>AI guess is not switched on yet — enter the real weight above.</p>
      <p className="mt-1 font-semibold">Use this as final weight?</p>
      <div className="mt-2 flex gap-2"><button type="button" disabled className="rounded-full bg-neutral-200 px-3 py-1.5 font-semibold opacity-60">Yes</button>
      <button type="button" onClick={()=>setAi(false)} className="rounded-full bg-neutral-100 px-3 py-1.5 font-semibold dark:bg-neutral-900">No, I will enter it</button></div></div>}
  </div>;
}
