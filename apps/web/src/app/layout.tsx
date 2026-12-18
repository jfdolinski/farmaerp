import type { Metadata } from "next";
import localFont from "next/font/local";
import { Suspense } from "react";
import { EnvironmentBanner } from "./environment-banner";
import { UppercaseTyping } from "./uppercase-typing";
import "./globals.css";

// Outfit (títulos e logotipo), servida pelo próprio site: nada é baixado de fora.
const brandFont = localFont({
  src: "./fonts/outfit-latin.woff2",
  weight: "100 900",
  variable: "--font-brand",
  display: "swap",
});

export const metadata: Metadata = {
  title: "Suri",
  description: "Retaguarda do Suri",
};

const MENU_SCRIPT =
  'try{if(localStorage.getItem("suri-menu")==="collapsed")document.documentElement.dataset.menu="collapsed"}catch(e){}';

export default function RootLayout({ children }: LayoutProps<"/">) {
  return (
    // O menu recolhido é lembrado no navegador e aplicado antes de a tela aparecer (sem piscar).
    <html lang="pt-BR" className={brandFont.variable} suppressHydrationWarning>
      <head>
        <script dangerouslySetInnerHTML={{ __html: MENU_SCRIPT }} />
      </head>
      <body>
        <Suspense fallback={null}>
          <EnvironmentBanner />
        </Suspense>
        <UppercaseTyping />
        {children}
      </body>
    </html>
  );
}
