"""Gera o inference.zip: handler + pacote alignfit (do exercises-dataset).

O pacote alignfit precisa ir junto porque os modelos (.pkl) são objetos
das classes dele e porque os atributos são calculados com o mesmo código
do treino.

Uso: python empacotar_inference.py <pasta alignfit> <zip de saída>
"""

import sys
import zipfile
from pathlib import Path

AQUI = Path(__file__).resolve().parent


def main():
    if len(sys.argv) != 3:
        sys.exit(__doc__)
    alignfit = Path(sys.argv[1]).resolve()
    saida = Path(sys.argv[2])
    if not (alignfit / "atributos.py").is_file():
        sys.exit(f"Pacote alignfit não encontrado em {alignfit}")

    saida.parent.mkdir(parents=True, exist_ok=True)
    with zipfile.ZipFile(saida, "w", zipfile.ZIP_DEFLATED) as z:
        z.write(AQUI / "inference.py", "inference.py")
        for arq in sorted(alignfit.glob("*.py")):
            z.write(arq, f"alignfit/{arq.name}")
    print(f"{saida}: inference.py + alignfit/ ({len(list(alignfit.glob('*.py')))} arquivos)")


if __name__ == "__main__":
    main()
