import * as pdfjsLib from './pdfjs/pdf.min.mjs';

const baseUrl = new URL('pdfjs/', document.baseURI).toString();
if (pdfjsLib && pdfjsLib.GlobalWorkerOptions) {
  pdfjsLib.GlobalWorkerOptions.workerSrc = `${baseUrl}pdf.worker.min.mjs`;
}
window.dartPdfJsBaseUrl = baseUrl;
window.pdfjsLib = pdfjsLib;
