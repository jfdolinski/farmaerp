import type { Metadata } from "next";
import localFont from "next/font/local";
import { Suspense } from "react";
import { EnvironmentBanner } from "./environment-banner";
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

export default function RootLayout({ children }: LayoutProps<"/">) {
  return (
    <html lang="pt-BR" className={brandFont.variable}>
      <body>
        <Suspense fallback={null}>
          <EnvironmentBanner />
        </Suspense>
        {children}
      </body>
    </html>
  );
}
