"use client";

import { useEffect, useRef, useState } from "react";
import { BrowserMultiFormatReader, type IScannerControls } from "@zxing/browser";
import { Camera, X } from "lucide-react";

export function BarcodeScanner({ onDetected, onClose }: { onDetected: (value: string) => void; onClose: () => void }) {
  const videoRef = useRef<HTMLVideoElement>(null);
  const [error, setError] = useState("");
  const [starting, setStarting] = useState(true);
  const [photoLoading, setPhotoLoading] = useState(false);

  useEffect(() => {
    const reader = new BrowserMultiFormatReader();
    let controls: IScannerControls | undefined;
    let stopped = false;
    if (!videoRef.current) return;
    reader.decodeFromVideoDevice(undefined, videoRef.current, (result) => {
      if (result && !stopped) {
        stopped = true;
        controls?.stop();
        onDetected(result.getText());
      }
    }).then((active) => {
      controls = active;
      setStarting(false);
      if (stopped) active.stop();
    }).catch((cause: unknown) => {
      setStarting(false);
      setError(cause instanceof Error ? cause.message : "Camera could not be started. Enter the barcode manually.");
    });
    return () => {
      stopped = true;
      controls?.stop();
    };
  }, [onDetected]);

  const readBarcodePhoto = async (event: React.ChangeEvent<HTMLInputElement>) => {
    const file = event.target.files?.[0];
    if (!file) return;
    setPhotoLoading(true);
    setError("");
    const imageUrl = URL.createObjectURL(file);
    try {
      const reader = new BrowserMultiFormatReader();
      const result = await reader.decodeFromImageUrl(imageUrl);
      onDetected(result.getText());
    } catch {
      setError("No barcode found in that photo. Try a clearer image or enter the barcode manually.");
    } finally {
      URL.revokeObjectURL(imageUrl);
      setPhotoLoading(false);
      event.target.value = "";
    }
  };

  return (
    <div className="scanner-backdrop" role="dialog" aria-modal="true" aria-label="Scan product barcode">
      <section className="scanner-card">
        <div className="scanner-heading">
          <div><span className="eyebrow">PRODUCT IDENTIFICATION</span><h2>Scan barcode</h2></div>
          <button type="button" className="icon-button" onClick={onClose} aria-label="Close scanner"><X size={18}/></button>
        </div>
        <div className="scanner-preview">
          <video ref={videoRef} muted playsInline autoPlay />
          <div className="scanner-frame"><i/></div>
        </div>
        {starting && <p className="scanner-status"><Camera size={15}/> Starting camera…</p>}
        {error && <p className="scanner-error">{error}</p>}
        <label className="scanner-photo">
          {photoLoading ? "Reading photo…" : "Take or upload a barcode photo"}
          <input type="file" accept="image/*" capture="environment" onChange={readBarcodePhoto} disabled={photoLoading} />
        </label>
        <p className="scanner-hint">You can also enter the barcode manually if the label is unclear.</p>
        <p className="scanner-help">Hold the barcode steady inside the frame. Camera access requires HTTPS and permission.</p>
        <button type="button" className="secondary-button" onClick={onClose}>Enter barcode manually</button>
      </section>
    </div>
  );
}
