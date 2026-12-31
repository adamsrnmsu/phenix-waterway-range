# The coach of drill.sh: green boxes and a text on the FUXA page that say where to look, one step at a time.
# drill.sh sets two tags of FUXA itself: coach_step (0 shows nothing) and coach_left (how long this step still takes).
# look: the names in the Telemetry list, or "badges" for the two comms badges. A line of text has room for 46 characters.
def steps: [
  {look: ["rtu-1.boat.location"],
   text: ["The boat sails to the lock chamber. Its place", "is rtu-1.boat.location: 0 is the start, 100 is", "the lower gate. Wait until it is through."]},
  {look: ["rtu-2.uppervalve.open", "rtu-1.lock.height"],
   text: ["The upper valve opens: 0 becomes 1. Now water", "runs into the lock chamber for 20 seconds, so", "the level must go from 5 m to 15 m.", "", "Watch rtu-1.lock.height until the time is up.", "Does it rise, or does it stay at 5?"]},
  {look: ["rtu-1.lock.height", "rtu-2.lock.height"],
   text: ["The two RTUs measure the same water.", "Do these two numbers agree?", "", "If they do not, one of them is wrong, and you", "do not know the level in the chamber."]},
  {look: ["badges"],
   text: ["Both badges say OK. That means: the RTU", "answers. It does not mean: the value is right."]},
  {look: ["rtu-1.lock.height"],
   text: ["Is this number right? Read the level at each", "step, from the water to this page:", "./drill.sh read", "", "The first step that differs from the water is", "the broken one. Then give your answer."]}
];

# the box around one name: its line in the Telemetry list of this page
def box($svg): if . == "badges" then {x: 893, y: 23, w: 344, h: 40} else . as $tag
  | ($svg | capture("id='VALT_\($tag | gsub("\\."; "\\."))' x='[0-9]+' y='(?<y>[0-9]+)'").y | tonumber) // error("the page has no line for \($tag)")
  | {x: 904, y: (. - 15), w: 342, h: 20} end
  | "<rect class='coach-box' x='\(.x)' y='\(.y)' width='\(.w)' height='\(.h)' rx='4' fill='#1a9c46' fill-opacity='0.16' stroke='#118a3a' stroke-width='3'/>"
  + "<polygon class='coach-box' points='\(.x - 24),\(.y + .h / 2 - 9) \(.x - 6),\(.y + .h / 2) \(.x - 24),\(.y + .h / 2 + 9)' fill='#118a3a'/>";
def say($x; $y; $size; $more): "<text x='\($x)' y='\($y)' font-size='\($size)' font-family='sans-serif' fill='#16324f' \($more)>\(.)</text>";

# the project with the coach in it
def coach: .hmi.views[0].svgcontent as $svg | (steps | length) as $n
  | .devices["0"].tags += {coach_step: {id: "coach_step", name: "coach.step", type: "number", init: "0"},
                           coach_left: {id: "coach_left", name: "coach.left", type: "string", init: ""}}
  | .hmi.views[0].items += (reduce range($n) as $i ({};
      ({variableId: "coach_step", variableSrc: "0", options: {}, bitmask: null}) as $tag
      | .["COACH_\($i + 1)"] = {id: "COACH_\($i + 1)", type: "svg-ext-shapes", name: "COACH_\($i + 1)", property: {events: [], actions: [
          $tag + {type: "show", range: {min: ($i + 1), max: ($i + 1)}},
          $tag + {type: "hide", range: {min: -1000000, max: $i}}, $tag + {type: "hide", range: {min: ($i + 2), max: 1000000}}]}})
    + {COACH_left: {id: "COACH_left", type: "svg-ext-value", name: "coach.left", label: "Value", property: {events: [],
        variable: "coach.left", variableId: "coach_left", variableSrc: "0", ranges: [{type: "unit", min: 0, max: 1000000, text: ""}]}}})
  | .hmi.views[0].svgcontent |= (rtrimstr("\n") | rtrimstr("</svg>"))
    + "<style>@keyframes coach{50%{opacity:.25}}.coach-box{animation:coach 1s linear infinite}@media (prefers-reduced-motion:reduce){.coach-box{animation:none}}</style>"
    + ([steps | to_entries[] | .key as $i | .value | "<g id='COACH_\($i + 1)' type='svg-ext-shapes' style='display:none'>"
        + "<rect x='900' y='444' width='350' height='200' rx='6' fill='#fff' stroke='#118a3a' stroke-width='3'/>"
        + ("Step \($i + 1) of \($n)" | say(914; 470; 16; "font-weight='bold'"))
        + ([.text | to_entries[] | .key as $l | .value | say(914; 498 + 21 * $l; 14; "")] | join(""))
        + ([.look[] | box($svg)] | join("")) + "</g>"] | join(""))
    + "<g id='COACH_left' type='svg-ext-value'><text id='COACHT_left' x='1236' y='472' text-anchor='end' font-size='20' font-weight='bold' font-family='sans-serif' fill='#118a3a'></text></g></svg>";
