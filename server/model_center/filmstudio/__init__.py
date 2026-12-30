"""FilmStudio native multi-GPU loader and prepared graph opener."""
from .parallel import FilmStudioLoader

NODE_CLASS_MAPPINGS = {"FilmStudioLoader": FilmStudioLoader}
NODE_DISPLAY_NAME_MAPPINGS = {"FilmStudioLoader": "电影工坊 · 多卡并行加载"}
WEB_DIRECTORY = "./web"
